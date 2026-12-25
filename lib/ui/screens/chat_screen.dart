import 'dart:async';
import 'dart:io';
import 'package:desktop_drop/desktop_drop.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:intl/intl.dart';
import 'package:uuid/uuid.dart';
import '../../models/chat_message.dart';
import '../../models/peer_device.dart';
import '../../services/call_service.dart';
import '../../services/local_server.dart';
import '../../services/native_audio_service.dart';
import '../../services/notification_service.dart';
import '../../services/storage_service.dart';
import '../../services/transfer_service.dart';
import '../../services/network_service.dart';
import '../../services/active_chat_tracker.dart';
import '../../services/active_transfer_tracker.dart';
import '../../theme/ios_animated_icons.dart';
import '../../theme/liquid_glass_surface.dart';
import '../../theme/liquid_glass_theme.dart';
import '../../theme/rubber_elastic.dart';
import '../../theme/responsive_layout.dart';
import '../widgets/attachment_sheet.dart';
import '../widgets/liquid_glass_context_menu.dart';
import '../widgets/liquid_glass_push_overlay.dart';
import '../widgets/liquid_glass_toast_overlay.dart';
import '../widgets/message_bubble.dart';
import '../widgets/typing_indicator.dart';
import 'call_screen.dart';

class ChatScreen extends StatefulWidget {
  final PeerDevice peer;
  final NetworkService? networkService;
  final StorageService storageService;
  final TransferService transferService;
  final CallService callService;
  final LocalServer? localServer;
  final Stream<ChatMessage>? incomingMessageStream;
  final Stream<ChatMessage>? incomingFileStream;
  final Stream<dynamic>? incomingReceiptStream;
  final Stream<Map<String, String>>? incomingDeleteStream;
  final Stream<Map<String, dynamic>>? incomingFileProgressStream;
  final Stream<dynamic>? incomingFileCancelStream;
  final Stream<Map<String, dynamic>>? incomingTypingStream;
  final VoidCallback? onClose;

  const ChatScreen({
    super.key,
    required this.peer,
    this.networkService,
    required this.storageService,
    required this.transferService,
    required this.callService,
    this.localServer,
    this.incomingMessageStream,
    this.incomingFileStream,
    this.incomingReceiptStream,
    this.incomingDeleteStream,
    this.incomingFileProgressStream,
    this.incomingFileCancelStream,
    this.incomingTypingStream,
    this.onClose,
  });

  @override
  State<ChatScreen> createState() => _ChatScreenState();
}

class _ChatScreenState extends State<ChatScreen> with WidgetsBindingObserver {
  final TextEditingController _textController = TextEditingController();
  final FocusNode _inputFocusNode = FocusNode();
  final ScrollController _scrollController = ScrollController();
  final List<ChatMessage> _messages = [];
  bool _isLoading = true;
  bool _isDragging = false;
  bool _isPeerTyping = false;
  bool _isSearching = false;
  final ValueNotifier<bool> _isChatMenuOpen = ValueNotifier<bool>(false);
  String _searchQuery = '';
  final TextEditingController _searchController = TextEditingController();
  ChatMessage? _replyingToMessage;
  String? _highlightedMessageId;
  Timer? _highlightTimer;
  final Map<String, GlobalKey> _messageKeys = {};
  int _resendBackoffSec = 5;
  DateTime? _nextResendAllowedAt;
  bool _isAppPaused = false;
  Timer? _peerTypingFallbackTimer;
  Timer? _myTypingDebounceTimer;
  bool _amTyping = false;
  DateTime? _lastTypingHeartbeat;
  VoidCallback? _prevQueueChanged;
  StreamSubscription? _msgSub;
  StreamSubscription? _fileSub;
  StreamSubscription? _receiptSub;
  StreamSubscription? _deleteSub;
  StreamSubscription? _fileProgressSub;
  StreamSubscription? _fileCancelSub;
  StreamSubscription? _typingSub;
  Timer? _outboxResendTimer;
  bool _isResending = false;
  bool _isPickingFile = false;
  Object? _activeChatToken;
  Object? _lastPeerStatusSig;
  int _historyEpoch = 0;

  void _handleBackNavigation() {
    if (_isSearching) {
      FocusScope.of(context).unfocus();
      setState(() {
        _isSearching = false;
        _searchQuery = '';
        _searchController.clear();
      });
      return;
    }
    if (widget.onClose != null) {
      widget.onClose!();
    } else if (Navigator.canPop(context)) {
      Navigator.pop(context, 'go_radar');
    }
  }

  Object _computePeerStatusSignature() {
    final ns = widget.networkService;
    final live = ns?.findPeerById(widget.peer.id) ?? widget.peer;
    return Object.hash(
      live.id,
      live.name,
      live.ip,
      live.port,
      live.rssi,
      live.bleAddress,
      live.isOnline,
      live.isWifiOnline,
      live.isBleOnline,
      ns?.isPeerReachableOnWifi(live) ?? false,
      ns?.isPeerReachableNow(live) ?? false,
      ns?.isWifiConnected ?? false,
      live.lastSeen.millisecondsSinceEpoch ~/ 30000,
    );
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _activeChatToken = ActiveChatTracker.enter(widget.peer.id);
    LiquidGlassPushController.instance.dismissForPeer(widget.peer.id);
    NotificationService().cancelPeerNotifications(widget.peer.id);
    _lastPeerStatusSig = _computePeerStatusSignature();
    widget.networkService?.addListener(_onNetworkChanged);
    _prevQueueChanged = widget.transferService.onTransferQueueChanged;
    widget.transferService.onTransferQueueChanged = _onTransferQueueChanged;
    _loadHistory();
    _setupStreams();
    _outboxResendTimer = Timer.periodic(const Duration(milliseconds: 5000), (_) {
      if (mounted && !_isAppPaused) {
        _resendPendingMessages();
      }
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _isAppPaused = false;
      _resendBackoffSec = 5;
      _nextResendAllowedAt = null;
      _resendPendingMessages();
    } else if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden) {
      _isAppPaused = true;
    }
  }

  void _onTransferQueueChanged() {
    _prevQueueChanged?.call();
    if (mounted) {
      setState(() {});
    }
  }

  void _onNetworkChanged() {
    if (!mounted) return;
    if (!_isAppPaused &&
        (widget.networkService?.isPeerReachableNow(widget.peer) ?? false)) {
      _resendPendingMessages();
    }
    final nextSig = _computePeerStatusSignature();
    if (nextSig != _lastPeerStatusSig) {
      _lastPeerStatusSig = nextSig;
      setState(() {});
    }
  }

  @override
  void didUpdateWidget(ChatScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.peer.id != widget.peer.id) {
      _historyEpoch++;
      ActiveChatTracker.exit(_activeChatToken);
      _activeChatToken = ActiveChatTracker.enter(widget.peer.id);
      LiquidGlassPushController.instance.dismissForPeer(widget.peer.id);
      NotificationService().cancelPeerNotifications(widget.peer.id);
      _lastPeerStatusSig = _computePeerStatusSignature();
      _messages.clear();
      _isPeerTyping = false;
      _peerTypingFallbackTimer?.cancel();
      _myTypingDebounceTimer?.cancel();
      _amTyping = false;
      _isSearching = false;
      _searchQuery = '';
      _searchController.clear();
      _replyingToMessage = null;
      _highlightedMessageId = null;
      _highlightTimer?.cancel();
      _messageKeys.clear();
      _resendBackoffSec = 5;
      _nextResendAllowedAt = null;
      _isResending = false;
      _loadHistory();
    }
  }

  Future<void> _loadHistory() async {
    final targetPeer = widget.peer;
    final epoch = ++_historyEpoch;
    final list = await widget.storageService.loadMessages(targetPeer.id);
    if (!mounted || epoch != _historyEpoch || widget.peer.id != targetPeer.id) return;
    final newlyReadIds = <String>[];
    for (final m in list) {
      if (!m.isMe && !m.isRead) {
        m.isRead = true;
        newlyReadIds.add(m.id);
      }
    }
    if (newlyReadIds.isNotEmpty) {
      await widget.storageService.updateMessages(targetPeer.id, (current) {
        bool changed = false;
        final readSet = newlyReadIds.toSet();
        for (final m in current) {
          if (readSet.contains(m.id) && !m.isRead) {
            m.isRead = true;
            changed = true;
          }
        }
        return changed;
      });
      if (!mounted || epoch != _historyEpoch || widget.peer.id != targetPeer.id) return;
      widget.transferService.sendReadReceipt(
        peer: targetPeer,
        messageIds: newlyReadIds,
      );
    }

    if (mounted) {
      final anim = ModalRoute.of(context)?.animation;
      if (anim != null && !anim.isCompleted) {
        final completer = Completer<void>();
        void listener(AnimationStatus status) {
          if (status == AnimationStatus.completed || status == AnimationStatus.dismissed) {
            anim.removeStatusListener(listener);
            if (!completer.isCompleted) completer.complete();
          }
        }
        anim.addStatusListener(listener);
        await completer.future;
        if (!mounted || epoch != _historyEpoch || widget.peer.id != targetPeer.id) return;
      }
      setState(() {
        final map = <String, ChatMessage>{};
        for (final m in list) {
          // Instantly restore active transfer progress, speed & ETA if transfer is ongoing or updated while away
          final active = ActiveTransferTracker.get(m.id);
          if (active != null) {
            if (active.status == MessageStatus.cancelled) {
              m.status = MessageStatus.cancelled;
              m.cancelReason = active.cancelReason;
              m.cacheCleared = active.cacheCleared || m.cacheCleared;
              m.pausedProgress = m.cacheCleared ? 0.0 : active.pausedProgress;
              m.transferStoppedAt = active.transferStoppedAt;
              m.transferProgress = 0.0;
              m.transferSpeed = null;
              m.timeRemaining = null;
            } else if (active.progress < 1.0) {
              m.transferProgress = active.progress;
              m.transferSpeed = active.speed;
              m.timeRemaining = active.timeRemaining;
            }
          }
          map[m.id] = m;
        }

        // Also inject any active in-transit transfers for this peer from ActiveTransferTracker
        for (final active in ActiveTransferTracker.getTransfersForPeer(widget.peer.id)) {
          if (!map.containsKey(active.messageId)) {
            final activeMsg = ChatMessage(
              id: active.messageId,
              senderId: active.isUpload ? widget.storageService.settings.deviceId : widget.peer.id,
              senderName: active.isUpload ? widget.storageService.settings.deviceName : widget.peer.name,
              receiverId: active.isUpload ? widget.peer.id : widget.storageService.settings.deviceId,
              type: MessageType.file,
              content: active.fileName,
              fileName: active.fileName,
              fileSize: active.fileSize,
              filePath: active.filePath,
              timestamp: active.startedAt,
              isMe: active.isUpload,
              status: active.status,
              transferProgress: active.progress,
              transferSpeed: active.speed,
              timeRemaining: active.timeRemaining,
              cancelReason: active.cancelReason,
              transferStoppedAt: active.transferStoppedAt,
              pausedProgress: active.cacheCleared ? 0.0 : active.pausedProgress,
              cacheCleared: active.cacheCleared,
              isRead: true,
            );
            map[active.messageId] = activeMsg;
          }
        }

        final sorted = map.values.toList()..sort((a, b) => a.timestamp.compareTo(b.timestamp));
        _messages
          ..clear()
          ..addAll(sorted);
        _isLoading = false;
      });
      _scrollToBottom();
      _resendPendingMessages();
    }
  }

  void _addOrUpdateMessage(ChatMessage msg) {
    final idx = _messages.indexWhere((m) => m.id == msg.id);
    if (idx != -1) {
      _messages[idx] = msg;
    } else {
      _messages.add(msg);
    }
  }

  Future<void> _resendPendingMessages() async {
    if (_isResending || _isAppPaused) return;
    final retryAt = _nextResendAllowedAt;
    if (retryAt != null && DateTime.now().isBefore(retryAt)) return;
    final targetPeer = widget.peer;
    final epoch = _historyEpoch;
    final pending = _messages
        .where((m) =>
            m.isMe &&
            m.type == MessageType.text &&
            (m.status == MessageStatus.sending ||
                m.status == MessageStatus.failed))
        .toList();
    if (pending.isEmpty) {
      _resendBackoffSec = 5;
      _nextResendAllowedAt = null;
      return;
    }

    _isResending = true;
    try {
      bool anyFailed = false;
      for (final m in pending) {
        if (!mounted || epoch != _historyEpoch || widget.peer.id != targetPeer.id) break;
        final res = await widget.transferService.sendTextMessage(
          peer: targetPeer,
          content: m.content,
          messageId: m.id,
          replyToMessageId: m.replyToMessageId,
          replyToSenderName: m.replyToSenderName,
          replyToContent: m.replyToContent,
          replyToType: m.replyToType,
        );
        if (!mounted || epoch != _historyEpoch || widget.peer.id != targetPeer.id) break;
        if (res.status == MessageStatus.delivered ||
            res.status == MessageStatus.sent) {
          targetPeer.lastSeen = DateTime.now();
          _resendBackoffSec = 5;
          _nextResendAllowedAt = null;
          setState(() {
            m.status = MessageStatus.delivered;
          });
          widget.storageService.saveMessages(targetPeer.id, _messages);
        } else {
          anyFailed = true;
          break;
        }
      }
      if (anyFailed) {
        _nextResendAllowedAt = DateTime.now().add(Duration(seconds: _resendBackoffSec));
        _resendBackoffSec = (_resendBackoffSec * 2).clamp(5, 60);
      }
    } finally {
      _isResending = false;
    }
  }

  Future<void> _retryMessage(ChatMessage msg) async {
    if (!msg.isMe) return;
    setState(() {
      msg.status = MessageStatus.sending;
    });
    final sent = await widget.transferService.sendTextMessage(
      peer: widget.peer,
      content: msg.content,
      messageId: msg.id,
      replyToMessageId: msg.replyToMessageId,
      replyToSenderName: msg.replyToSenderName,
      replyToContent: msg.replyToContent,
      replyToType: msg.replyToType,
    );
    if (mounted) {
      setState(() {
        msg.status = sent.status;
      });
      widget.storageService.saveMessages(widget.peer.id, _messages);
    }
  }

  void _setupStreams() {
    _msgSub = widget.incomingMessageStream?.listen((msg) {
      final matchesPeer = msg.senderId == widget.peer.id ||
          (msg.type == MessageType.call && msg.receiverId == widget.peer.id);
      if (matchesPeer && mounted) {
        msg.isRead = true;
        _peerTypingFallbackTimer?.cancel();
        setState(() {
          _isPeerTyping = false;
          final idx = _messages.indexWhere((m) => m.id == msg.id);
          if (idx != -1) {
            _messages[idx] = msg;
          } else {
            _messages.add(msg);
          }
        });
        widget.storageService.saveMessages(widget.peer.id, _messages);
        if (!msg.isMe && msg.type != MessageType.call) {
          widget.transferService.sendReadReceipt(peer: widget.peer, messageIds: [msg.id]);
        }
        _scrollToBottom();
      }
    });

    _fileSub = widget.incomingFileStream?.listen((fileMsg) {
      if (fileMsg.senderId == widget.peer.id && mounted) {
        fileMsg.isRead = true;
        _peerTypingFallbackTimer?.cancel();
        setState(() {
          _isPeerTyping = false;
          final idx = _messages.indexWhere((m) => m.id == fileMsg.id);
          if (idx != -1) {
            _messages[idx] = fileMsg;
          } else {
            _messages.add(fileMsg);
          }
        });
        widget.storageService.saveMessages(widget.peer.id, _messages);
        widget.transferService.sendReadReceipt(peer: widget.peer, messageIds: [fileMsg.id]);
        _scrollToBottom();
      }
    });

    _fileProgressSub = widget.incomingFileProgressStream?.listen((data) {
      final messageId = data['messageId'] as String?;
      final progress = (data['progress'] as num?)?.toDouble() ?? 0.0;
      final speed = data['speed'] as String? ?? '';
      final timeRemaining = data['timeRemaining'] as String? ?? '';
      if (messageId != null && mounted) {
        final idx = _messages.indexWhere((m) => m.id == messageId);
        if (idx != -1) {
          final existing = _messages[idx];
          if (existing.status == MessageStatus.cancelled ||
              existing.status == MessageStatus.failed) {
            return;
          }
          if (progress < 1.0 &&
              (existing.transferProgress - progress).abs() < 0.005 &&
              (speed.isEmpty || speed == (existing.transferSpeed ?? '')) &&
              timeRemaining == (existing.timeRemaining ?? '')) {
            return;
          }
          setState(() {
            _messages[idx].transferProgress = progress;
            if (speed.isNotEmpty) {
              _messages[idx].transferSpeed = speed;
            }
            _messages[idx].timeRemaining = timeRemaining;
            if (_messages[idx].isMe) {
              if (progress >= 1.0) {
                _messages[idx].status = MessageStatus.delivered;
                _messages[idx].transferProgress = 1.0;
                _messages[idx].transferSpeed = null;
                _messages[idx].timeRemaining = null;
              }
            } else {
              if (progress >= 1.0) {
                _messages[idx].status = MessageStatus.received;
                _messages[idx].transferProgress = 1.0;
                _messages[idx].transferSpeed = null;
                _messages[idx].timeRemaining = null;
              }
            }
          });
          if (progress >= 1.0 && existing.isMe) {
            widget.storageService.saveMessages(widget.peer.id, _messages);
          }
        } else {
          // If message not yet in local list, check ActiveTransferTracker
          final active = ActiveTransferTracker.get(messageId);
          if (active != null && active.peerId == widget.peer.id) {
            final activeMsg = ChatMessage(
              id: active.messageId,
              senderId: active.isUpload ? widget.storageService.settings.deviceId : widget.peer.id,
              senderName: active.isUpload ? widget.storageService.settings.deviceName : widget.peer.name,
              receiverId: active.isUpload ? widget.peer.id : widget.storageService.settings.deviceId,
              type: MessageType.file,
              content: active.fileName,
              fileName: active.fileName,
              fileSize: active.fileSize,
              filePath: active.filePath,
              timestamp: active.startedAt,
              isMe: active.isUpload,
              status: active.status,
              transferProgress: progress,
              transferSpeed: speed,
              timeRemaining: timeRemaining,
              cancelReason: active.cancelReason,
              isRead: true,
            );
            setState(() {
              _messages.add(activeMsg);
              _messages.sort((a, b) => a.timestamp.compareTo(b.timestamp));
            });
          }
        }
      }
    });

    _fileCancelSub = widget.incomingFileCancelStream?.listen((data) {
      final String? messageId = (data is Map) ? data['messageId'] as String? : data?.toString();
      final String reason = (data is Map) ? (data['reason'] as String? ?? 'Cancelled') : 'Cancelled';
      final bool discardCache = data is Map && data['discardCache'] == true;
      final String? cancelFileName = (data is Map) ? data['fileName'] as String? : null;
      final int cancelFileSize = (data is Map) ? ((data['fileSize'] as num?)?.toInt() ?? 0) : 0;
      final double? pausedProgress = (data is Map) ? (data['pausedProgress'] as num?)?.toDouble() : null;
      final DateTime? stoppedAt = (data is Map && data['stoppedAt'] != null)
          ? DateTime.tryParse(data['stoppedAt'] as String)
          : DateTime.now();
      if (messageId != null && mounted) {
        bool matchedAny = false;
        final hasOtherActiveSameFile = cancelFileName != null &&
            cancelFileName.isNotEmpty &&
            _messages.any((m) =>
                m.id != messageId &&
                m.type == MessageType.file &&
                m.fileName == cancelFileName &&
                (cancelFileSize <= 0 || m.fileSize == cancelFileSize) &&
                m.status == MessageStatus.sending);
        setState(() {
          for (final m in _messages) {
            final matchesId = m.id == messageId;
            final matchesStoppedSameFile = discardCache &&
                !hasOtherActiveSameFile &&
                cancelFileName != null &&
                cancelFileName.isNotEmpty &&
                m.type == MessageType.file &&
                m.fileName == cancelFileName &&
                (cancelFileSize <= 0 || m.fileSize == cancelFileSize) &&
                (m.status == MessageStatus.failed ||
                    m.status == MessageStatus.cancelled);
            if (!matchesId && !matchesStoppedSameFile) continue;
            matchedAny = true;
            m.status = MessageStatus.cancelled;
            m.cancelReason = reason;
            m.cacheCleared = discardCache || m.cacheCleared;
            m.pausedProgress = m.cacheCleared ? 0.0 : (pausedProgress ?? m.transferProgress);
            m.transferStoppedAt = stoppedAt;
            m.transferProgress = 0.0;
            m.transferSpeed = null;
            m.timeRemaining = null;
          }
        });
        if (matchedAny) {
          widget.storageService.saveMessages(widget.peer.id, _messages);
        }
      }
    });

    _receiptSub = widget.incomingReceiptStream?.listen((data) {
      final readerId = (data is Map) ? data['readerId'] as String? : data.toString();
      final ids = (data is Map) ? (data['messageIds'] as List<dynamic>?)?.map((e) => e.toString()).toSet() : null;
      final isDeliveryAck = data is Map && data['isDeliveryAck'] == true;

      if (readerId == widget.peer.id && mounted) {
        bool changed = false;
        setState(() {
          for (final m in _messages) {
            if (!m.isMe || ids == null || ids.isEmpty || !ids.contains(m.id)) {
              continue;
            }
            if (isDeliveryAck &&
                (m.status == MessageStatus.sending ||
                    m.status == MessageStatus.sent ||
                    m.status == MessageStatus.failed)) {
              m.status = MessageStatus.delivered;
              changed = true;
            } else if (!isDeliveryAck &&
                (m.status == MessageStatus.delivered ||
                    m.status == MessageStatus.sent ||
                    m.status == MessageStatus.sending ||
                    m.status == MessageStatus.failed)) {
              // Mark as read once peer confirms receipt.
              m.status = MessageStatus.read;
              changed = true;
            }
          }
        });
        if (changed) {
          widget.storageService.saveMessages(widget.peer.id, _messages);
        }
      }
    });

    _deleteSub = widget.incomingDeleteStream?.listen((data) {
      final messageId = data['messageId'];
      final peerId = data['peerId'];
      if (peerId == widget.peer.id && messageId != null && mounted) {
        setState(() {
          for (final m in _messages) {
            if (m.id == messageId) {
              m.isDeleted = true;
              m.content = '🚫 This message was deleted';
              break;
            }
          }
        });
      }
    });

    _typingSub = widget.incomingTypingStream?.listen((data) {
      final peerId = data['peerId'] as String?;
      final isTyping = data['isTyping'] as bool? ?? false;
      final ip = data['ip'] as String?;
      final matchesPeer = (peerId != null && peerId == widget.peer.id) ||
                          (ip != null && ip == widget.peer.ip);
      if (matchesPeer && mounted) {
        _peerTypingFallbackTimer?.cancel();
        setState(() {
          _isPeerTyping = isTyping;
        });
        if (isTyping) {
          _peerTypingFallbackTimer = Timer(const Duration(milliseconds: 2000), () {
            if (mounted && _isPeerTyping) {
              setState(() {
                _isPeerTyping = false;
              });
            }
          });
          _scrollToBottom();
        }
      }
    });
  }

  void _scrollToBottom() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scrollController.hasClients) return;
      final target = _scrollController.position.maxScrollExtent;
      _scrollController
          .animateTo(
            target,
            duration: const Duration(milliseconds: 220),
            curve: Curves.easeOutCubic,
          )
          .whenComplete(() {
        if (!mounted || !_scrollController.hasClients) return;
        final pos = _scrollController.position;
        if (pos.maxScrollExtent - pos.pixels > 4.0) {
          _scrollController.jumpTo(pos.maxScrollExtent);
        }
      });
    });
  }

  void _handleMyTextChanged(String text) {
    final peerReachable =
        widget.networkService?.isPeerReachableNow(widget.peer) ?? true;
    if (!peerReachable) {
      if (_amTyping) {
        _amTyping = false;
        _lastTypingHeartbeat = null;
        _myTypingDebounceTimer?.cancel();
      }
      return;
    }
    if (text.trim().isNotEmpty) {
      final now = DateTime.now();
      // Send immediately on first char, and periodically every 800ms while actively typing
      if (!_amTyping ||
          _lastTypingHeartbeat == null ||
          now.difference(_lastTypingHeartbeat!).inMilliseconds >= 800) {
        _amTyping = true;
        _lastTypingHeartbeat = now;
        widget.transferService.sendTypingStatus(
          peer: widget.peer,
          isTyping: true,
        );
      }
      _myTypingDebounceTimer?.cancel();
      _myTypingDebounceTimer = Timer(const Duration(milliseconds: 1200), () {
        if (_amTyping) {
          _amTyping = false;
          _lastTypingHeartbeat = null;
          widget.transferService.sendTypingStatus(
            peer: widget.peer,
            isTyping: false,
          );
        }
      });
    } else {
      if (_amTyping) {
        _amTyping = false;
        _lastTypingHeartbeat = null;
        _myTypingDebounceTimer?.cancel();
        widget.transferService.sendTypingStatus(
          peer: widget.peer,
          isTyping: false,
        );
      }
    }
  }

  Future<void> _sendText() async {
    final text = _textController.text.trim();
    if (text.isEmpty) return;

    if (_amTyping) {
      _amTyping = false;
      _lastTypingHeartbeat = null;
      _myTypingDebounceTimer?.cancel();
      widget.transferService.sendTypingStatus(
        peer: widget.peer,
        isTyping: false,
      );
    }

    final replyTarget = _replyingToMessage;
    final replyId = replyTarget?.id;
    final replySender = replyTarget != null
        ? (replyTarget.isMe ? widget.storageService.settings.deviceName : replyTarget.senderName)
        : null;
    final replyContent = replyTarget != null
        ? ChatMessage.sanitizeReplyPreview(
            replyTarget.type == MessageType.file
                ? (replyTarget.relativePath ?? replyTarget.fileName ?? 'File')
                : replyTarget.content,
          )
        : null;
    final replyType = replyTarget?.type.name;

    _textController.clear();
    if (!_isSearching) {
      _inputFocusNode.requestFocus();
    }
    unawaited(widget.storageService.unhideChatPeer(widget.peer.id));

    final messageId = const Uuid().v4();
    final tempMsg = ChatMessage(
      id: messageId,
      senderId: widget.storageService.settings.deviceId,
      senderName: widget.storageService.settings.deviceName,
      receiverId: widget.peer.id,
      type: MessageType.text,
      content: text,
      timestamp: DateTime.now(),
      isMe: true,
      status: MessageStatus.sending,
      isRead: true,
      replyToMessageId: replyId != null && replyContent != null ? replyId : null,
      replyToSenderName: replyId != null && replyContent != null ? replySender : null,
      replyToContent: replyId != null && replyContent != null ? replyContent : null,
      replyToType: replyId != null && replyContent != null ? replyType : null,
    );

    // Instant UI feedback with clock icon
    setState(() {
      _replyingToMessage = null;
      _addOrUpdateMessage(tempMsg);
    });
    _scrollToBottom();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && !_isSearching) {
        _inputFocusNode.requestFocus();
      }
    });

    final sentMsg = await widget.transferService.sendTextMessage(
      peer: widget.peer,
      content: text,
      messageId: messageId,
      replyToMessageId: tempMsg.replyToMessageId,
      replyToSenderName: tempMsg.replyToSenderName,
      replyToContent: tempMsg.replyToContent,
      replyToType: tempMsg.replyToType,
    );

    if (mounted) {
      setState(() {
        tempMsg.status = sentMsg.status;
        tempMsg.transport = sentMsg.transport;
      });
      widget.storageService.saveMessages(widget.peer.id, _messages);
    }
  }

  Future<void> _sendFileDirectly(
    File file,
    String fileName, {
    int? knownFileSize,
    String? relativePath,
  }) async {
    final targetPeer = widget.peer;
    final useContentUri = Platform.isAndroid && TransferService.isContentUri(file.path);
    final fileSize = (knownFileSize != null && knownFileSize > 0)
        ? knownFileSize
        : (useContentUri
            ? await NativeAudioService.getContentUriLength(file.path)
            : await file.length());
    final messageId = const Uuid().v4();

    final tempMsg = ChatMessage(
      id: messageId,
      senderId: widget.storageService.settings.deviceId,
      senderName: widget.storageService.settings.deviceName,
      receiverId: targetPeer.id,
      type: MessageType.file,
      content: fileName,
      fileName: fileName,
      fileSize: fileSize,
      filePath: file.path,
      relativePath: relativePath,
      timestamp: DateTime.now(),
      isMe: true,
      status: MessageStatus.sending,
      transferProgress: 0.01,
      isRead: true,
    );

    if (!mounted) return;
    setState(() {
      _addOrUpdateMessage(tempMsg);
    });
    _scrollToBottom();
    await widget.storageService.unhideChatPeer(targetPeer.id);
    await widget.storageService.updateMessages(targetPeer.id, (existing) {
      if (existing.any((m) => m.id == tempMsg.id)) return false;
      existing.add(tempMsg);
      return true;
    });

    ActiveTransferTracker.updateProgress(
      messageId: messageId,
      peerId: targetPeer.id,
      fileName: fileName,
      fileSize: fileSize,
      filePath: file.path,
      isUpload: true,
      progress: 0.01,
      speed: '',
    );

    // Reset notification state once; main.dart's transferService.onUploadProgress
    // owns the single persistent sending progress notification across screen changes.
    NotificationService().resetTransferNotificationState(messageId);

    try {
      final progressThrottleWatch = Stopwatch()..start();
      double lastUiProgress = -1;
      final sentMessage = await widget.transferService.sendFile(
        peer: targetPeer,
        file: file,
        originalFileName: fileName,
        messageId: messageId,
        knownFileSize: fileSize,
        relativePath: relativePath,
        onProgress: (progress, speedStr, timeRemaining) {
          ActiveTransferTracker.updateProgress(
            messageId: messageId,
            peerId: targetPeer.id,
            fileName: fileName,
            fileSize: fileSize,
            filePath: file.path,
            isUpload: true,
            progress: progress,
            speed: speedStr,
            timeRemaining: timeRemaining,
          );
          if (mounted && widget.peer.id == targetPeer.id) {
            final moved = (progress - lastUiProgress).abs() >= 0.01 ||
                progress >= 1.0 ||
                progress <= 0.0;
            if (moved || progressThrottleWatch.elapsedMilliseconds >= 100) {
              lastUiProgress = progress;
              progressThrottleWatch.reset();
              setState(() {
                tempMsg.transferProgress = progress;
                tempMsg.transferSpeed = speedStr;
                tempMsg.timeRemaining = timeRemaining;
              });
            }
          }
        },
      );

      // Cancel progress notification on sender
      NotificationService().cancelFileTransferNotification(messageId);
      if (sentMessage.status == MessageStatus.delivered) {
        ActiveTransferTracker.markCompleted(messageId);
      } else if (sentMessage.status == MessageStatus.cancelled) {
        ActiveTransferTracker.markCancelled(
          messageId,
          reason: sentMessage.cancelReason ?? 'Cancelled',
          pausedProgress: sentMessage.pausedProgress,
          stoppedAt: sentMessage.transferStoppedAt,
        );
      } else {
        ActiveTransferTracker.markFailed(
          messageId,
          reason: sentMessage.cancelReason ?? 'Failed',
          pausedProgress: sentMessage.pausedProgress,
          stoppedAt: sentMessage.transferStoppedAt,
        );
        if (mounted &&
            sentMessage.cancelReason != null &&
            sentMessage.cancelReason!.isNotEmpty) {
          LiquidGlassToastController.instance.showError(
            sentMessage.cancelReason!.toLowerCase().contains('storage')
                ? 'Not Enough Storage'
                : 'Transfer Failed',
            subtitle: sentMessage.cancelReason!,
          );
        }
      }

      // ALWAYS persist completion or failure reason to storage so returning to chat loads accurately
      await widget.storageService.updateMessages(targetPeer.id, (allMsgs) {
        final index = allMsgs.indexWhere((m) => m.id == tempMsg.id);
        if (index == -1) return false;
        if (allMsgs[index].status == MessageStatus.cancelled) {
          return false;
        }
        allMsgs[index] = sentMessage;
        return true;
      });

      if (mounted && widget.peer.id == targetPeer.id) {
        final currentIdx = _messages.indexWhere((m) => m.id == tempMsg.id);
        final trackerState = ActiveTransferTracker.get(tempMsg.id);
        final alreadyCancelled = currentIdx != -1 &&
            (_messages[currentIdx].status == MessageStatus.cancelled ||
                _messages[currentIdx].cacheCleared ||
                trackerState?.cacheCleared == true);
        if (currentIdx != -1 && !alreadyCancelled) {
          setState(() {
            _messages[currentIdx] = sentMessage;
          });
        }
      }
    } catch (e) {
      final stoppedAt = DateTime.now();
      final pausedPct = tempMsg.transferProgress;
      NotificationService().cancelFileTransferNotification(messageId);
      ActiveTransferTracker.markFailed(
        messageId,
        reason: 'Failed',
        pausedProgress: pausedPct,
        stoppedAt: stoppedAt,
      );
      await widget.storageService.updateMessages(targetPeer.id, (allMsgs) {
        final index = allMsgs.indexWhere((m) => m.id == tempMsg.id);
        if (index == -1 || allMsgs[index].status == MessageStatus.cancelled) return false;
        allMsgs[index].status = MessageStatus.failed;
        allMsgs[index].cancelReason = 'Connection interrupted';
        allMsgs[index].pausedProgress = pausedPct;
        allMsgs[index].transferStoppedAt = stoppedAt;
        allMsgs[index].transferSpeed = null;
        allMsgs[index].timeRemaining = null;
        return true;
      });
      if (mounted && widget.peer.id == targetPeer.id) {
        final currentIdx = _messages.indexWhere((m) => m.id == tempMsg.id);
        if (currentIdx != -1) {
          setState(() {
            _messages[currentIdx].status = MessageStatus.failed;
            _messages[currentIdx].cancelReason = 'Connection interrupted';
            _messages[currentIdx].pausedProgress = pausedPct;
            _messages[currentIdx].transferStoppedAt = stoppedAt;
            _messages[currentIdx].transferSpeed = null;
            _messages[currentIdx].timeRemaining = null;
          });
        }
      }
    }
  }

  Future<void> _cancelFileTransfer(ChatMessage message) async {
    final reason = message.isMe ? 'Cancelled by sender' : 'Cancelled by receiver';
    final stoppedAt = DateTime.now();
    final pausedPct = message.transferProgress > 0 ? message.transferProgress : (message.pausedProgress ?? 0.0);
    ActiveTransferTracker.markCancelled(
      message.id,
      reason: 'Cancelled by you',
      pausedProgress: pausedPct,
      stoppedAt: stoppedAt,
    );
    setState(() {
      message.status = MessageStatus.cancelled;
      message.cancelReason = 'Cancelled by you';
      message.pausedProgress = pausedPct;
      message.transferStoppedAt = stoppedAt;
      message.transferProgress = 0.0;
      message.transferSpeed = null;
      message.timeRemaining = null;
    });
    widget.storageService.saveMessages(widget.peer.id, _messages);
    NotificationService().cancelFileTransferNotification(message.id);

    try {
      if (message.isMe) {
        await widget.transferService.cancelTransfer(messageId: message.id, peer: widget.peer, reason: reason);
      } else {
        widget.localServer?.cancelIncomingTransfer(message.id, reason: reason);
        await widget.transferService.cancelTransfer(messageId: message.id, peer: widget.peer, reason: reason);
      }
    } catch (_) {}
  }

  void _showActiveCancelMenu(ChatMessage message) {
    showLiquidGlassContextMenu<void>(
      context: context,
      accentColor: LiquidGlassTheme.systemOrange,
      title: 'Stop Transfer?',
      subtitle: 'Pause to keep the 30-min resume cache, or cancel anyway to delete the partial file on both devices.',
      actions: [
        LiquidGlassContextAction(
          label: 'Pause (Resume for 30 min)',
          icon: CupertinoIcons.pause_circle,
          onTap: () => _cancelFileTransfer(message),
        ),
        LiquidGlassContextAction(
          label: 'Cancel Anyway',
          subtitle: 'Clears 30-min cache & deletes partial file',
          icon: CupertinoIcons.trash_fill,
          isDestructive: true,
          onTap: () {
            Future.delayed(const Duration(milliseconds: 120), () {
              if (mounted) _confirmCancelTransferAnyway(message);
            });
          },
        ),
      ],
      cancelLabel: 'Keep Transferring',
    );
  }

  void _confirmCancelTransferAnyway(ChatMessage message) {
    showLiquidGlassContextMenu<void>(
      context: context,
      accentColor: LiquidGlassTheme.systemRed,
      title: 'Cancel Transfer Anyway?',
      subtitle:
          'This cancels the 30-minute resume window on both devices and deletes the half-transferred file from the receiver\'s device. Sending again will start from 0%.',
      actions: [
        LiquidGlassContextAction(
          label: 'Cancel Anyway & Delete',
          icon: CupertinoIcons.trash_fill,
          isDestructive: true,
          onTap: () => _discardTransferCachePermanently(message),
        ),
      ],
      cancelLabel: 'Keep Resume Cache',
    );
  }

  Future<void> _discardTransferCachePermanently(ChatMessage message) async {
    final stoppedAt = DateTime.now();
    const localReason = 'Cancelled · partial file deleted';
    final peerReason = message.isMe
        ? 'Cancelled by sender · cache deleted'
        : 'Cancelled by receiver · cache deleted';
    ActiveTransferTracker.markCancelled(
      message.id,
      reason: localReason,
      pausedProgress: 0.0,
      stoppedAt: stoppedAt,
      cacheCleared: true,
    );
    if (mounted) {
      final hasOtherActiveSameFile = message.fileName != null &&
          message.fileName!.isNotEmpty &&
          _messages.any((m) =>
              m.id != message.id &&
              m.type == MessageType.file &&
              m.fileName == message.fileName &&
              ((message.fileSize ?? 0) <= 0 || m.fileSize == message.fileSize) &&
              m.status == MessageStatus.sending);
      setState(() {
        for (final m in _messages) {
          final matchesId = m.id == message.id;
          final matchesStoppedSameFile = !hasOtherActiveSameFile &&
              message.fileName != null &&
              message.fileName!.isNotEmpty &&
              m.type == MessageType.file &&
              m.fileName == message.fileName &&
              ((message.fileSize ?? 0) <= 0 || m.fileSize == message.fileSize) &&
              (m.status == MessageStatus.failed ||
                  m.status == MessageStatus.cancelled);
          if (!matchesId && !matchesStoppedSameFile) continue;
          m.status = MessageStatus.cancelled;
          m.cancelReason = localReason;
          m.cacheCleared = true;
          m.pausedProgress = 0.0;
          m.transferStoppedAt = stoppedAt;
          m.transferProgress = 0.0;
          m.transferSpeed = null;
          m.timeRemaining = null;
          ActiveTransferTracker.markCancelled(
            m.id,
            reason: localReason,
            pausedProgress: 0.0,
            stoppedAt: stoppedAt,
            cacheCleared: true,
          );
        }
      });
    }
    await widget.storageService.saveMessages(widget.peer.id, _messages);
    await NotificationService().cancelFileTransferNotification(message.id);

    if (!message.isMe && widget.localServer != null) {
      await widget.localServer!.purgePartialCache(
        messageId: message.id,
        senderId: message.senderId,
        fileName: message.fileName,
        fileSize: message.fileSize ?? 0,
        reason: localReason,
      );
    }

    final peerAcked = await widget.transferService.cancelTransfer(
      messageId: message.id,
      peer: widget.peer,
      reason: peerReason,
      discardCache: true,
      fileName: message.fileName,
      fileSize: message.fileSize,
    );

    if (mounted) {
      LiquidGlassToastController.instance.showInfo(
        'Transfer Cancelled',
        subtitle: peerAcked
            ? '30-min cache cleared & partial file deleted on both devices.'
            : 'Cancelled locally · Could not reach peer right now.',
      );
    }
  }

  Future<void> _retryTransfer(ChatMessage message) async {
    final targetPeer = widget.peer;
    final path = message.filePath;
    final isContent = Platform.isAndroid && TransferService.isContentUri(path);
    final exists = (path != null && path.isNotEmpty)
        ? (isContent
            ? await NativeAudioService.checkContentUriExists(path)
            : await File(path).exists())
        : false;
    if (!exists) {
      if (!mounted) return;
      LiquidGlassToastController.instance.showError(
        'Original File Missing',
        subtitle: message.fileName ?? 'File not found on device',
      );
      return;
    }

    final file = File(path);
    final fileName = message.fileName ?? 'File';
    final fileSize = isContent
        ? ((message.fileSize != null && message.fileSize! > 0)
            ? message.fileSize!
            : await NativeAudioService.getContentUriLength(path))
        : await file.length();
    await widget.storageService.unhideChatPeer(targetPeer.id);
    if (!mounted) return;

    setState(() {
      message.status = MessageStatus.sending;
      message.cancelReason = null;
      message.cacheCleared = false;
      message.pausedProgress = null;
      message.transferStoppedAt = null;
      message.transferSpeed = 'Resuming...';
    });

    await widget.storageService.updateMessages(targetPeer.id, (existing) {
      final idx = existing.indexWhere((m) => m.id == message.id);
      if (idx != -1) {
        existing[idx] = message;
      } else {
        existing.add(message);
      }
      return true;
    });

    ActiveTransferTracker.updateProgress(
      messageId: message.id,
      peerId: targetPeer.id,
      fileName: fileName,
      fileSize: fileSize,
      filePath: file.path,
      isUpload: true,
      progress: message.transferProgress,
      speed: 'Resuming...',
    );

    NotificationService().resetTransferNotificationState(message.id);

    try {
      final retryThrottleWatch = Stopwatch()..start();
      double lastRetryUiProgress = -1;
      final sentMessage = await widget.transferService.sendFile(
        peer: targetPeer,
        file: file,
        originalFileName: fileName,
        messageId: message.id,
        knownFileSize: fileSize,
        relativePath: message.relativePath,
        onProgress: (progress, speedStr, timeRemaining) {
          ActiveTransferTracker.updateProgress(
            messageId: message.id,
            peerId: targetPeer.id,
            fileName: fileName,
            fileSize: fileSize,
            filePath: file.path,
            isUpload: true,
            progress: progress,
            speed: speedStr,
            timeRemaining: timeRemaining,
          );
          if (mounted && widget.peer.id == targetPeer.id) {
            final moved = (progress - lastRetryUiProgress).abs() >= 0.01 ||
                progress >= 1.0 ||
                progress <= 0.0;
            if (moved || retryThrottleWatch.elapsedMilliseconds >= 100) {
              lastRetryUiProgress = progress;
              retryThrottleWatch.reset();
              setState(() {
                message.transferProgress = progress;
                message.transferSpeed = speedStr;
                message.timeRemaining = timeRemaining;
              });
            }
          }
        },
      );

      NotificationService().cancelFileTransferNotification(message.id);
      if (sentMessage.status == MessageStatus.delivered) {
        ActiveTransferTracker.markCompleted(message.id);
      } else if (sentMessage.status == MessageStatus.cancelled) {
        ActiveTransferTracker.markCancelled(
          message.id,
          reason: sentMessage.cancelReason ?? 'Cancelled',
          pausedProgress: sentMessage.pausedProgress,
          stoppedAt: sentMessage.transferStoppedAt,
        );
      } else {
        ActiveTransferTracker.markFailed(
          message.id,
          reason: sentMessage.cancelReason ?? 'Connection interrupted',
          pausedProgress: sentMessage.pausedProgress,
          stoppedAt: sentMessage.transferStoppedAt,
        );
        if (mounted &&
            sentMessage.cancelReason != null &&
            sentMessage.cancelReason!.isNotEmpty) {
          LiquidGlassToastController.instance.showError(
            sentMessage.cancelReason!.toLowerCase().contains('storage')
                ? 'Not Enough Storage'
                : 'Transfer Failed',
            subtitle: sentMessage.cancelReason!,
          );
        }
      }

      await widget.storageService.updateMessages(targetPeer.id, (allMsgs) {
        final index = allMsgs.indexWhere((m) => m.id == message.id);
        if (index == -1 || allMsgs[index].status == MessageStatus.cancelled) return false;
        allMsgs[index] = sentMessage;
        return true;
      });

      if (mounted && widget.peer.id == targetPeer.id) {
        final currentIdx = _messages.indexWhere((m) => m.id == message.id);
        final trackerState = ActiveTransferTracker.get(message.id);
        final alreadyCancelled = currentIdx != -1 &&
            (_messages[currentIdx].status == MessageStatus.cancelled ||
                _messages[currentIdx].cacheCleared ||
                trackerState?.cacheCleared == true);
        if (currentIdx != -1) {
          setState(() {
            if (!alreadyCancelled) {
              _messages[currentIdx] = sentMessage;
            }
          });
        }
      }
    } catch (e) {
      final stoppedAt = DateTime.now();
      final pausedPct = message.transferProgress;
      NotificationService().cancelFileTransferNotification(message.id);
      ActiveTransferTracker.markFailed(
        message.id,
        reason: 'Connection interrupted',
        pausedProgress: pausedPct,
        stoppedAt: stoppedAt,
      );
      await widget.storageService.updateMessages(targetPeer.id, (allMsgs) {
        final index = allMsgs.indexWhere((m) => m.id == message.id);
        if (index == -1 || allMsgs[index].status == MessageStatus.cancelled) return false;
        allMsgs[index].status = MessageStatus.failed;
        allMsgs[index].cancelReason = 'Connection interrupted';
        allMsgs[index].pausedProgress = pausedPct;
        allMsgs[index].transferStoppedAt = stoppedAt;
        return true;
      });
      if (mounted && widget.peer.id == targetPeer.id) {
        setState(() {
          message.status = MessageStatus.failed;
          message.cancelReason = 'Connection interrupted';
          message.pausedProgress = pausedPct;
          message.transferStoppedAt = stoppedAt;
          message.transferSpeed = null;
          message.timeRemaining = null;
        });
      }
    }
  }

  Future<void> _pickAndSendFile({FileType type = FileType.any}) async {
    if (_isPickingFile) {
      LiquidGlassToastController.instance.showInfo(
        'File Picker Busy',
        subtitle: 'Opening your previous selection — please wait a moment.',
      );
      return;
    }
    _isPickingFile = true;
    final picked = <({String path, String name, int? size})>[];
    try {
      if (Platform.isAndroid) {
        final nativeItems = await NativeAudioService.pickFilesNative(
          isImage: type == FileType.image,
        );
        for (final item in nativeItems) {
          picked.add((
            path: item.path,
            name: item.name,
            size: item.size > 0 ? item.size : null,
          ));
        }
      } else {
        final platformFiles = await FilePicker.pickFiles(type: type);
        for (final pf in platformFiles) {
          final p = pf.path;
          if (p != null && p.isNotEmpty) {
            picked.add((path: p, name: pf.name, size: null));
          }
        }
      }
    } on PlatformException catch (e) {
      debugPrint('Platform error picking file: ${e.code} ${e.message}');
      if (!mounted) return;
      if (e.code == 'already_active') {
        LiquidGlassToastController.instance.showInfo(
          'File Picker Still Open',
          subtitle: 'Please finish or close the active picker window first.',
        );
      } else {
        LiquidGlassToastController.instance.showError(
          'File Picker Failed',
          subtitle: e.message ?? e.code,
        );
      }
      return;
    } catch (e) {
      debugPrint('Error picking file: $e');
      if (mounted) {
        LiquidGlassToastController.instance.showError(
          'Could Not Open File Picker',
          subtitle: '$e',
        );
      }
      return;
    } finally {
      // Unlock picker immediately after selection returns so big transfers NEVER make the picker busy.
      _isPickingFile = false;
    }

    if (picked.isEmpty) return;

    // Start realtime streaming for every selected file through the fair round-robin + Priority First scheduler.
    for (final item in picked) {
      unawaited(_sendFileDirectly(
        File(item.path),
        item.name,
        knownFileSize: item.size,
      ));
    }
  }

  Future<void> _sendDirectoryEntries(Directory dir) async {
    final folderName = dir.uri.pathSegments.lastWhere(
      (s) => s.isNotEmpty,
      orElse: () => 'Folder',
    );
    final collected = <({File file, String name, String relPath})>[];
    final rootPath = dir.path.endsWith(Platform.pathSeparator)
        ? dir.path
        : '${dir.path}${Platform.pathSeparator}';
    const maxFiles = 500;
    try {
      await for (final entity in dir.list(recursive: true, followLinks: false)) {
        if (collected.length >= maxFiles) break;
        if (entity is! File) continue;
        final type = await FileSystemEntity.type(entity.path, followLinks: false);
        if (type != FileSystemEntityType.file) continue;
        if (!entity.path.startsWith(rootPath)) continue;
        final innerRel = entity.path
            .substring(rootPath.length)
            .replaceAll('\\', '/');
        final fullRel = '$folderName/$innerRel';
        try {
          final safeRel = LocalServer.sanitizeRelativePath(fullRel);
          if (safeRel == null) continue;
          final name = safeRel.split('/').last;
          collected.add((file: entity, name: name, relPath: safeRel));
        } catch (_) {
          continue;
        }
      }
    } catch (e) {
      if (mounted) {
        LiquidGlassToastController.instance.showError(
          'Cannot Read Folder',
          subtitle: '$e',
        );
      }
      return;
    }

    if (collected.isEmpty) {
      if (mounted) {
        LiquidGlassToastController.instance.showInfo(
          'Folder Empty',
          subtitle: 'No transferable files found in $folderName',
        );
      }
      return;
    }
    if (mounted) {
      LiquidGlassToastController.instance.showInfo(
        'Sending $folderName',
        subtitle: '${collected.length} ${collected.length == 1 ? 'file' : 'files'} queued with structure preserved',
      );
    }
    // Stream folder entries with bounded concurrency (max 3 active) so 500-file folders
    // never open 500 simultaneous HTTP requests, file handles, or disk writes.
    const maxConcurrent = 3;
    var nextIdx = 0;
    Future<void> runWorker() async {
      while (mounted) {
        final idx = nextIdx++;
        if (idx >= collected.length) return;
        final entry = collected[idx];
        await _sendFileDirectly(
          entry.file,
          entry.name,
          relativePath: entry.relPath,
        );
      }
    }
    final workers = List.generate(
      collected.length < maxConcurrent ? collected.length : maxConcurrent,
      (_) => runWorker(),
    );
    unawaited(Future.wait(workers));
  }

  Future<void> _pickAndSendFolder() async {
    if (_isPickingFile) return;
    _isPickingFile = true;
    String? dirPath;
    try {
      // ignore: deprecated_member_use
      dirPath = await FilePicker.getDirectoryPath();
    } catch (e) {
      if (mounted) {
        LiquidGlassToastController.instance.showError(
          'Folder Picker Failed',
          subtitle: '$e',
        );
      }
      return;
    } finally {
      _isPickingFile = false;
    }
    if (dirPath == null || dirPath.isEmpty) return;
    await _sendDirectoryEntries(Directory(dirPath));
  }

  Future<void> _sendClipboardText() async {
    try {
      final clip = await Clipboard.getData('text/plain');
      final text = clip?.text?.trim() ?? '';
      if (text.isEmpty) {
        if (mounted) {
          LiquidGlassToastController.instance.showInfo(
            'Clipboard Empty',
            subtitle: 'Copy text or a link first, then tap Clipboard to send.',
          );
        }
        return;
      }
      _textController.text = text;
      await _sendText();
    } catch (e) {
      if (mounted) {
        LiquidGlassToastController.instance.showError(
          'Clipboard Unavailable',
          subtitle: '$e',
        );
      }
    }
  }

  void _showAttachmentSheet() {
    showLiquidGlassModalSheet(
      context: context,
      builder: (_) => AttachmentSheet(
        onPickFile: () => _pickAndSendFile(type: FileType.any),
        onPickMedia: () => _pickAndSendFile(type: FileType.image),
        onPickFolder: Platform.isAndroid || Platform.isIOS ? null : _pickAndSendFolder,
        onSendClipboard: _sendClipboardText,
        onStartCall: () => _startCall(isVideo: false),
        onStartVideoCall: () => _startCall(isVideo: true),
      ),
    );
  }

  void _startCall({bool isVideo = false}) {
    widget.callService.initiateCall(widget.peer, isVideo: isVideo);
    Navigator.push(
      context,
      LiquidGlassPageRoute(
        settings: const RouteSettings(name: '/call'),
        builder: (_) => CallScreen(
          callService: widget.callService,
          peer: widget.peer,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final isDark = LiquidGlassTheme.isDark(context);
    final ink = LiquidGlassTheme.ink(context);
    final inkMuted = LiquidGlassTheme.inkMuted(context);
    final accent = LiquidGlassTheme.primary;
    final accentInk = LiquidGlassTheme.accentInk(context);
    final glass = widget.storageService.settings.glassStrength;

    final bool isWifiPeer = widget.peer.isWifiOnline;
    final bool isBlePeer = widget.peer.isBleOnline &&
        widget.storageService.settings.isBluetoothHybridEnabled;

    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        _handleBackNavigation();
      },
      child: DropTarget(
        onDragEntered: (_) => setState(() => _isDragging = true),
        onDragExited: (_) => setState(() => _isDragging = false),
        onDragDone: (details) async {
          setState(() => _isDragging = false);
          for (final item in details.files) {
            if (item.path.isNotEmpty) {
              try {
                final type = await FileSystemEntity.type(item.path, followLinks: false);
                if (type == FileSystemEntityType.directory && mounted) {
                  await _sendDirectoryEntries(Directory(item.path));
                } else if (type == FileSystemEntityType.file && mounted) {
                  unawaited(_sendFileDirectly(File(item.path), item.name));
                }
              } catch (e) {
                if (mounted) {
                  LiquidGlassToastController.instance.showError(
                    'Cannot Send Item',
                    subtitle: '$e',
                  );
                }
              }
            }
          }
        },
        child: Scaffold(
          backgroundColor: isDark ? LiquidGlassTheme.bgDark : LiquidGlassTheme.bgLight,
          body: LiquidGlassBackdropCanvas(
            child: Stack(
              clipBehavior: Clip.none,
              children: [
                LiquidGlassOverlayColumn(
                  children: [
                    // Floating iOS 27.3 Liquid Glass Top Header Bar
                    SafeArea(
                      bottom: false,
                      child: RepaintBoundary(
                        child: Padding(
                        padding: const EdgeInsets.fromLTRB(10, 6, 10, 4),
                        child: LiquidGlassSurface(
                          borderRadius: 26,
                          glassStrength: glass,
                          liveBlur: false,
                          fillOpacity: isDark
                              ? (0.46 * glass).clamp(0.18, 0.72)
                              : (0.44 * glass).clamp(0.18, 0.74),
                          padding: const EdgeInsets.symmetric(horizontal: 10.0, vertical: 8.0),
                          child: Row(
                            children: [
                              LiquidGlassTapButton(
                                onTap: _handleBackNavigation,
                                width: 38,
                                height: 38,
                                borderRadius: 19,
                                stretchLimit: 16.0,
                                stretchIntensity: 0.34,
                                semanticLabel: widget.onClose != null ? 'Close' : 'Back',
                                child: widget.onClose != null
                                    ? Icon(CupertinoIcons.xmark, size: 19, color: ink)
                                    : Transform.translate(
                                        offset: const Offset(-1.0, 0.0),
                                        child: Icon(CupertinoIcons.chevron_back, size: 19, color: ink),
                                      ),
                              ),
                              const SizedBox(width: 9),
                              Container(
                                width: 40,
                                height: 40,
                                decoration: BoxDecoration(
                                  color: accent.withValues(alpha: isDark ? 0.22 : 0.14),
                                  shape: BoxShape.circle,
                                  border: Border.all(
                                    color: Colors.white.withValues(alpha: isDark ? 0.16 : 0.65),
                                  ),
                                ),
                                child: Center(
                                  child: Icon(widget.peer.platformIcon, color: accentInk, size: 20),
                                ),
                              ),
                              const SizedBox(width: 10),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Text(
                                      widget.peer.name,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(fontSize: 15.5, fontWeight: FontWeight.w800, color: ink),
                                    ),
                                    Builder(builder: (_) {
                                      final activeSends = _messages.where((m) =>
                                          m.type == MessageType.file &&
                                          m.isMe &&
                                          m.status == MessageStatus.sending &&
                                          m.transferProgress < 1.0).toList();
                                      final activeRecvs = _messages.where((m) =>
                                          m.type == MessageType.file &&
                                          !m.isMe &&
                                          m.status == MessageStatus.sending &&
                                          m.transferProgress < 1.0).toList();
                                      if (activeSends.isNotEmpty) {
                                        final avg = (activeSends.fold<double>(0.0, (s, m) => s + m.transferProgress) /
                                                activeSends.length *
                                                100)
                                            .toInt();
                                        final label = activeSends.length == 1
                                            ? 'Sending ${activeSends.first.fileName ?? 'File'} ($avg%)'
                                            : 'Sending ${activeSends.length} files · $avg%';
                                        return Row(
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            SizedBox(
                                              width: 10,
                                              height: 10,
                                              child: CircularProgressIndicator(
                                                strokeWidth: 2,
                                                valueColor: AlwaysStoppedAnimation<Color>(accentInk),
                                              ),
                                            ),
                                            const SizedBox(width: 5),
                                            Flexible(
                                              child: Text(
                                                label,
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                                style: TextStyle(fontSize: 11.5, color: accentInk, fontWeight: FontWeight.w700),
                                              ),
                                            ),
                                          ],
                                        );
                                      }
                                      if (activeRecvs.isNotEmpty) {
                                        final avg = (activeRecvs.fold<double>(0.0, (s, m) => s + m.transferProgress) /
                                                activeRecvs.length *
                                                100)
                                            .toInt();
                                        final recvColor = isDark
                                            ? LiquidGlassTheme.sageLeaf
                                            : LiquidGlassTheme.emeraldSpruce;
                                        final label = activeRecvs.length == 1
                                            ? 'Receiving ${activeRecvs.first.fileName ?? 'File'} ($avg%)'
                                            : 'Receiving ${activeRecvs.length} files · $avg%';
                                        return Row(
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            SizedBox(
                                              width: 10,
                                              height: 10,
                                              child: CircularProgressIndicator(
                                                strokeWidth: 2,
                                                valueColor: AlwaysStoppedAnimation<Color>(recvColor),
                                              ),
                                            ),
                                            const SizedBox(width: 5),
                                            Flexible(
                                              child: Text(
                                                label,
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                                style: TextStyle(
                                                  fontSize: 11.5,
                                                  color: recvColor,
                                                  fontWeight: FontWeight.w700,
                                                ),
                                              ),
                                            ),
                                          ],
                                        );
                                      }
                                      if (_isPeerTyping) {
                                        return const HeaderTypingIndicator();
                                      }
                                      return const SizedBox.shrink();
                                    }),
                                    if (!_isPeerTyping &&
                                        !_messages.any((m) =>
                                            m.type == MessageType.file &&
                                            m.status == MessageStatus.sending &&
                                            m.transferProgress < 1.0))
                                      Row(
                                        children: [
                                          Container(
                                            width: 7,
                                            height: 7,
                                            decoration: BoxDecoration(
                                              color: isWifiPeer
                                                  ? LiquidGlassTheme.systemGreen
                                                  : ((widget.networkService?.isPeerReachableOnWifi(widget.peer) ?? false) &&
                                                          widget.storageService.settings.transportMode != 'bluetooth'
                                                      ? LiquidGlassTheme.systemOrange
                                                      : (isBlePeer
                                                          ? LiquidGlassTheme.systemCyan
                                                          : LiquidGlassTheme.sageLeaf.withValues(alpha: 0.45))),
                                              shape: BoxShape.circle,
                                            ),
                                          ),
                                          const SizedBox(width: 5),
                                          Flexible(
                                            child: Text(
                                              isWifiPeer
                                                  ? '${widget.peer.ip.split(':').first}${isBlePeer ? ' · Hybrid BLE' : ' · Wi-Fi'}'
                                                  : ((widget.networkService?.isPeerReachableOnWifi(widget.peer) ?? false) &&
                                                          widget.storageService.settings.transportMode != 'bluetooth'
                                                      ? 'On Wi-Fi · Standby (Wake via Push)'
                                                      : (isBlePeer
                                                          ? 'Bluetooth Mesh${widget.peer.rssi != null ? ' · ${widget.peer.rssi} dBm' : ''}'
                                                          : 'Offline · Queues until nearby')),
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: TextStyle(
                                                fontSize: 11.5,
                                                color: isWifiPeer
                                                    ? LiquidGlassTheme.semanticInk(context, LiquidGlassTheme.systemGreen)
                                                    : ((widget.networkService?.isPeerReachableOnWifi(widget.peer) ?? false) &&
                                                            widget.storageService.settings.transportMode != 'bluetooth'
                                                        ? LiquidGlassTheme.semanticInk(context, LiquidGlassTheme.systemOrange)
                                                        : (isBlePeer
                                                            ? LiquidGlassTheme.semanticInk(context, LiquidGlassTheme.systemCyan)
                                                            : inkMuted)),
                                                fontWeight: FontWeight.w600,
                                              ),
                                            ),
                                          ),
                                        ],
                                      ),
                                  ],
                                ),
                              ),
                              LiquidGlassTapButton(
                                onTap: () => _startCall(isVideo: false),
                                width: 38,
                                height: 38,
                                borderRadius: 19,
                                stretchLimit: 16.0,
                                stretchIntensity: 0.34,
                                semanticLabel: 'Voice call',
                                tintColor: LiquidGlassTheme.systemGreen.withValues(alpha: isDark ? 0.22 : 0.13),
                                accentWetColor: LiquidGlassTheme.systemGreen,
                                child: IOSAnimatedIcon(
                                  kind: IOSSymbolKind.phone,
                                  size: 18,
                                  color: LiquidGlassTheme.semanticInk(context, LiquidGlassTheme.systemGreen),
                                  isDark: isDark,
                                ),
                              ),
                              const SizedBox(width: 6),
                              LiquidGlassTapButton(
                                onTap: () => _startCall(isVideo: true),
                                width: 38,
                                height: 38,
                                borderRadius: 19,
                                stretchLimit: 16.0,
                                stretchIntensity: 0.34,
                                semanticLabel: 'Video call',
                                tintColor: LiquidGlassTheme.systemViolet.withValues(alpha: isDark ? 0.24 : 0.13),
                                accentWetColor: LiquidGlassTheme.systemViolet,
                                child: IOSAnimatedIcon(
                                  kind: IOSSymbolKind.video,
                                  size: 18,
                                  color: LiquidGlassTheme.semanticInk(context, LiquidGlassTheme.systemViolet),
                                  isDark: isDark,
                                ),
                              ),
                              const SizedBox(width: 6),
                              Builder(
                                builder: (menuBtnCtx) => ValueListenableBuilder<bool>(
                                  valueListenable: _isChatMenuOpen,
                                  builder: (_, menuOpen, btnChild) => AnimatedScale(
                                    scale: menuOpen ? 0.84 : 1.0,
                                    duration: const Duration(milliseconds: 140),
                                    curve: Curves.easeOutCubic,
                                    child: AnimatedOpacity(
                                      opacity: menuOpen ? 0.0 : 1.0,
                                      duration: Duration(milliseconds: menuOpen ? 60 : 140),
                                      child: btnChild,
                                    ),
                                  ),
                                  child: LiquidGlassTapButton(
                                    onTap: () => _showChatMenu(
                                      anchorRect: anchorRectOf(menuBtnCtx),
                                    ),
                                    width: 38,
                                    height: 38,
                                    borderRadius: 19,
                                    stretchLimit: 16.0,
                                    stretchIntensity: 0.34,
                                    semanticLabel: 'Chat options',
                                    child: Icon(
                                      CupertinoIcons.ellipsis_vertical,
                                      size: 19,
                                      color: ink,
                                    ),
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                    ),

                    // Transport & Privacy Chip
                    Padding(
                      padding: const EdgeInsets.only(top: 4, bottom: 2),
                      child: LiquidGlassSurface(
                        borderRadius: 16,
                        glassStrength: glass * 0.8,
                        liveBlur: false,
                        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            IOSAnimatedIcon(
                              kind: (isWifiPeer ||
                                      ((widget.networkService?.isPeerReachableOnWifi(widget.peer) ?? false) &&
                                          widget.storageService.settings.transportMode != 'bluetooth'))
                                  ? IOSSymbolKind.lockShield
                                  : IOSSymbolKind.bluetooth,
                              size: 13,
                              color: isBlePeer &&
                                      !isWifiPeer &&
                                      !((widget.networkService?.isPeerReachableOnWifi(widget.peer) ?? false) &&
                                          widget.storageService.settings.transportMode != 'bluetooth')
                                  ? LiquidGlassTheme.systemCyan
                                  : accentInk,
                              active: true,
                              isDark: isDark,
                            ),
                            const SizedBox(width: 6),
                            Flexible(
                              child: Text(
                                isWifiPeer
                                    ? 'Direct P2P LAN · Zero Cloud · Local Transfer'
                                    : ((widget.networkService?.isPeerReachableOnWifi(widget.peer) ?? false) &&
                                            widget.storageService.settings.transportMode != 'bluetooth')
                                        ? 'Same Wi-Fi · Wake Push Ready (App Closed)'
                                        : (isBlePeer && widget.storageService.settings.isBluetoothHybridEnabled)
                                            ? 'Hybrid Bluetooth Mesh · Offline Relay Active'
                                            : 'Peer Offline · Messages Queue for Delivery',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(fontSize: 11, color: inkMuted, fontWeight: FontWeight.w600),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),

                    if (_isSearching)
                      Padding(
                        padding: const EdgeInsets.fromLTRB(12, 6, 12, 4),
                        child: LiquidGlassSurface(
                          borderRadius: 20,
                          glassStrength: glass,
                          liveBlur: false,
                          fillOpacity: isDark
                              ? (0.46 * glass).clamp(0.18, 0.72)
                              : (0.44 * glass).clamp(0.18, 0.74),
                          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                          child: Row(
                            children: [
                              const SizedBox(width: 4),
                              Icon(CupertinoIcons.search, size: 16, color: accentInk),
                              const SizedBox(width: 8),
                              Expanded(
                                child: TextField(
                                  controller: _searchController,
                                  style: TextStyle(fontSize: 14, color: ink),
                                  decoration: InputDecoration(
                                    hintText: 'Search chat messages and files...',
                                    hintStyle: TextStyle(fontSize: 13, color: inkMuted),
                                    border: InputBorder.none,
                                    isDense: true,
                                  ),
                                  onChanged: (val) => setState(() => _searchQuery = val.trim()),
                                ),
                              ),
                              if (_searchQuery.isNotEmpty)
                                RubberElasticTap(
                                  pressedScale: 0.88,
                                  stretchLimit: 12.0,
                                  stretchIntensity: 0.28,
                                  borderRadius: BorderRadius.circular(12),
                                  semanticLabel: 'Clear search',
                                  onTap: () {
                                    _searchController.clear();
                                    setState(() => _searchQuery = '');
                                  },
                                  child: SizedBox(
                                    width: 36,
                                    height: 36,
                                    child: Center(
                                      child: Icon(CupertinoIcons.clear_circled_solid, size: 16, color: inkMuted),
                                    ),
                                  ),
                                ),
                              RubberElasticTap(
                                pressedScale: 0.90,
                                stretchLimit: 12.0,
                                stretchIntensity: 0.26,
                                borderRadius: BorderRadius.circular(12),
                                semanticLabel: 'Close search',
                                onTap: () {
                                  FocusScope.of(context).unfocus();
                                  setState(() {
                                    _isSearching = false;
                                    _searchQuery = '';
                                    _searchController.clear();
                                  });
                                },
                                child: Padding(
                                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                                  child: Text('Close', style: TextStyle(fontSize: 13, color: accentInk, fontWeight: FontWeight.w700)),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),

                    // Message Stream List
                    Expanded(
                      child: _isLoading
                          ? const Center(child: CupertinoActivityIndicator(radius: 14))
                          : () {
                              final filtered = _searchQuery.isEmpty
                                  ? _messages
                                  : _messages.where((m) {
                                      final q = _searchQuery.toLowerCase();
                                      final contentMatch = m.content.toLowerCase().contains(q);
                                      final fileMatch = m.fileName != null && m.fileName!.toLowerCase().contains(q);
                                      return contentMatch || fileMatch;
                                    }).toList();

                              if (filtered.isEmpty) {
                                if (_searchQuery.isNotEmpty) {
                                  return Center(
                                    child: SingleChildScrollView(
                                      padding: const EdgeInsets.all(24.0),
                                      child: Column(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          Icon(CupertinoIcons.search, size: 40, color: inkMuted),
                                          const SizedBox(height: 10),
                                          Text(
                                            'No messages found for "$_searchQuery"',
                                            textAlign: TextAlign.center,
                                            style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: inkMuted),
                                          ),
                                        ],
                                      ),
                                    ),
                                  );
                                }
                                return _buildEmptyState();
                              }

                              return ListView.builder(
                                controller: _scrollController,
                                addRepaintBoundaries: true,
                                addAutomaticKeepAlives: true,
                                physics: GlassLockableScrollPhysics.platform(bouncingOnIos: Platform.isIOS),
                                padding: const EdgeInsets.symmetric(horizontal: 6.0, vertical: 10.0),
                                itemCount: filtered.length + (_isPeerTyping && _searchQuery.isEmpty ? 1 : 0),
                                itemBuilder: (context, index) {
                                  if (index == filtered.length) {
                                    return TypingIndicatorBubble(peerName: widget.peer.name);
                                  }
                                  final msg = filtered[index];
                                  final itemKey = _messageKeys.putIfAbsent(msg.id, GlobalKey.new);
                                  return KeyedSubtree(
                                    key: itemKey,
                                    child: Builder(
                                      builder: (bubbleCtx) => MessageBubble(
                                        key: ValueKey(msg.id),
                                        message: msg,
                                        currentUserName: widget.storageService.settings.deviceName,
                                        isHighlighted: _highlightedMessageId == msg.id,
                                        onReply: _startReply,
                                        onTapReplyQuote: _jumpToMessage,
                                        onRetry: () => _retryMessage(msg),
                                        onLongPress: () => _showMessageOptions(
                                          msg,
                                          anchorRect: anchorRectOf(bubbleCtx),
                                        ),
                                        onCancelTransfer: _showActiveCancelMenu,
                                        onCancelTransferAnyway: _confirmCancelTransferAnyway,
                                        onRetryTransfer: _retryTransfer,
                                        isPriority: widget.transferService.isHighPriority(msg.id),
                                        isQueuedBehindPriority: widget.transferService.isQueuedBehindPriority(msg.id),
                                        showPriorityControl: msg.isMe &&
                                            msg.type == MessageType.file &&
                                            msg.status == MessageStatus.sending &&
                                            msg.transferProgress < 1.0 &&
                                            (widget.transferService.activeUploadCount >= 2 ||
                                                widget.transferService.isHighPriority(msg.id)),
                                        onTogglePriority: (m) {
                                          widget.transferService.toggleTransferPriority(m.id);
                                          setState(() {});
                                        },
                                      ),
                                    ),
                                  );
                                },
                              );
                            }(),
                    ),

                    // Duplicate floating transfer bar removed: active sending/receiving
                    // progress, speed, ETA, cancel, and Priority First live inside each MessageBubble.

                    // Floating iOS 27.3 Liquid Glass Composer
                    RepaintBoundary(child: _buildInputBar()),
                  ],
                ),

                if (_isDragging)
                  Positioned.fill(
                    child: Container(
                      color: accent.withValues(alpha: 0.35),
                      child: Center(
                        child: LiquidGlassSurface(
                          borderRadius: 28,
                          glassStrength: 0.85,
                          liveBlur: false,
                          accentWetColor: accent,
                          padding: const EdgeInsets.symmetric(horizontal: 32, vertical: 24),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(CupertinoIcons.arrow_down_doc_fill, size: 48, color: accentInk),
                              const SizedBox(height: 14),
                              Text(
                                'Drop to stream file instantly',
                                style: TextStyle(fontSize: 18, fontWeight: FontWeight.w800, color: ink),
                              ),
                              const SizedBox(height: 6),
                              Text(
                                'Sending directly to ${widget.peer.name}',
                                style: TextStyle(fontSize: 13, color: inkMuted),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildEmptyState() {
    final ink = LiquidGlassTheme.ink(context);
    final inkMuted = LiquidGlassTheme.inkMuted(context);
    final accent = LiquidGlassTheme.primary;
    final glass = widget.storageService.settings.glassStrength;

    return SafeArea(
      child: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(28.0),
          child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 380),
          child: LiquidGlassSurface(
            borderRadius: 28,
            glassStrength: glass,
            liveBlur: false,
            accentWetColor: accent,
            padding: const EdgeInsets.all(24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 66,
                  height: 66,
                  decoration: BoxDecoration(
                    gradient: LiquidGlassTheme.primaryGradient(),
                    shape: BoxShape.circle,
                  ),
                  child: const Center(
                    child: IOSAnimatedIcon(
                      kind: IOSSymbolKind.chats,
                      size: 30,
                      color: Colors.white,
                      active: true,
                      isDark: true,
                    ),
                  ),
                ),
                const SizedBox(height: 16),
                Text(
                  'Chat with ${widget.peer.name}',
                  textAlign: TextAlign.center,
                  style: TextStyle(fontSize: 18, fontWeight: FontWeight.w800, color: ink),
                ),
                const SizedBox(height: 8),
                Text(
                  'Send encrypted local chats, HD video calls, or full-size files over Wi-Fi and Hybrid Bluetooth Mesh.',
                  textAlign: TextAlign.center,
                  style: TextStyle(fontSize: 13, color: inkMuted, height: 1.42),
                ),
              ],
            ),
          ),
        ),
        ),
      ),
    );
  }

  void _startReply(ChatMessage message) {
    if (message.isDeleted || message.type == MessageType.call) return;
    setState(() => _replyingToMessage = message);
    if (!_isSearching) {
      _inputFocusNode.requestFocus();
    }
  }

  void _jumpToMessage(String messageId) {
    final targetIdx = _messages.indexWhere((m) => m.id == messageId);
    if (targetIdx == -1) {
      LiquidGlassToastController.instance.showInfo(
        'Original Message Unavailable',
        subtitle: 'It may have been deleted from this chat',
      );
      return;
    }
    if (_searchQuery.isNotEmpty) {
      setState(() {
        _searchQuery = '';
        _searchController.clear();
        _isSearching = false;
      });
    }

    void flashHighlight() {
      _highlightTimer?.cancel();
      if (mounted) {
        setState(() => _highlightedMessageId = messageId);
      }
      _highlightTimer = Timer(const Duration(milliseconds: 1200), () {
        if (mounted && _highlightedMessageId == messageId) {
          setState(() => _highlightedMessageId = null);
        }
      });
    }

    final keyCtx = _messageKeys[messageId]?.currentContext;
    if (keyCtx != null) {
      Scrollable.ensureVisible(
        keyCtx,
        alignment: 0.45,
        duration: const Duration(milliseconds: 280),
        curve: Curves.easeOutCubic,
      );
      flashHighlight();
      return;
    }

    if (_scrollController.hasClients && _messages.isNotEmpty) {
      final pos = _scrollController.position;
      final frac = (targetIdx / _messages.length).clamp(0.0, 1.0);
      _scrollController.jumpTo(pos.maxScrollExtent * frac);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        final mountedCtx = _messageKeys[messageId]?.currentContext;
        if (mountedCtx != null) {
          Scrollable.ensureVisible(
            mountedCtx,
            alignment: 0.45,
            duration: const Duration(milliseconds: 220),
            curve: Curves.easeOutCubic,
          );
        }
        flashHighlight();
      });
    } else {
      flashHighlight();
    }
  }

  Widget _buildReplyPreviewStrip(BuildContext context) {
    final target = _replyingToMessage;
    if (target == null) return const SizedBox.shrink();
    final isDark = LiquidGlassTheme.isDark(context);
    final accent = LiquidGlassTheme.primary;
    final senderLabel = target.isMe ? 'You' : target.senderName;
    final preview = target.type == MessageType.file
        ? (target.relativePath ?? target.fileName ?? 'File')
        : (ChatMessage.sanitizeReplyPreview(target.content, maxLen: 120) ?? '');

    return Container(
      margin: const EdgeInsets.only(bottom: 6.0, left: 2.0, right: 2.0),
      padding: const EdgeInsets.fromLTRB(10.0, 7.0, 6.0, 7.0),
      decoration: BoxDecoration(
        color: isDark ? Colors.white.withValues(alpha: 0.08) : Colors.black.withValues(alpha: 0.05),
        borderRadius: BorderRadius.circular(14.0),
        border: Border(
          left: BorderSide(color: accent, width: 3.0),
        ),
      ),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  'Replying to $senderLabel',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w800,
                    color: LiquidGlassTheme.accentInk(context),
                  ),
                ),
                const SizedBox(height: 1.5),
                Row(
                  children: [
                    if (target.type == MessageType.file) ...[
                      Icon(CupertinoIcons.doc_fill, size: 12.0, color: LiquidGlassTheme.inkMuted(context)),
                      const SizedBox(width: 4.0),
                    ],
                    Expanded(
                      child: Text(
                        preview,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12.5,
                          color: LiquidGlassTheme.inkSecondary(context),
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
          IconButton(
            onPressed: () => setState(() => _replyingToMessage = null),
            visualDensity: VisualDensity.compact,
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
            icon: Icon(
              CupertinoIcons.xmark_circle_fill,
              size: 18.0,
              color: LiquidGlassTheme.inkMuted(context),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildInputBar() {
    final isDark = LiquidGlassTheme.isDark(context);
    final ink = LiquidGlassTheme.ink(context);
    final inkMuted = LiquidGlassTheme.inkMuted(context);
    final accent = LiquidGlassTheme.primary;
    final glass = widget.storageService.settings.glassStrength;

    return SafeArea(
      top: false,
      child: Padding(
        padding: EdgeInsets.fromLTRB(
          ResponsiveLayout.horizontalPadding(context),
          6.0,
          ResponsiveLayout.horizontalPadding(context),
          10.0,
        ),
        child: LiquidGlassSurface(
          borderRadius: 28.0,
          glassStrength: glass,
          liveBlur: false,
          fillOpacity: isDark
              ? (0.46 * glass).clamp(0.18, 0.72)
              : (0.44 * glass).clamp(0.18, 0.74),
          padding: const EdgeInsets.symmetric(horizontal: 8.0, vertical: 6.0),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              AnimatedSize(
                duration: const Duration(milliseconds: 180),
                curve: Curves.easeOutCubic,
                child: _buildReplyPreviewStrip(context),
              ),
              Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              LiquidGlassTapButton(
                onTap: () {
                  HapticFeedback.lightImpact();
                  _showAttachmentSheet();
                },
                width: 42,
                height: 42,
                borderRadius: 21,
                stretchLimit: 16.0,
                stretchIntensity: 0.34,
                semanticLabel: 'Attachments & Calls',
                tintColor: LiquidGlassTheme.systemBlue.withValues(alpha: isDark ? 0.24 : 0.13),
                accentWetColor: LiquidGlassTheme.systemBlue,
                child: IOSAnimatedIcon(
                  kind: IOSSymbolKind.plusToClose,
                  size: 19,
                  color: LiquidGlassTheme.semanticInk(context, LiquidGlassTheme.systemBlue),
                  isDark: isDark,
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Container(
                  decoration: BoxDecoration(
                    color: isDark
                        ? Colors.white.withValues(alpha: 0.08)
                        : Colors.black.withValues(alpha: 0.05),
                    borderRadius: BorderRadius.circular(20.0),
                  ),
                  padding: const EdgeInsets.symmetric(horizontal: 14.0),
                  child: TextField(
                    controller: _textController,
                    focusNode: _inputFocusNode,
                    minLines: 1,
                    maxLines: 5,
                    textInputAction: TextInputAction.send,
                    textCapitalization: TextCapitalization.sentences,
                    cursorColor: accent,
                    style: TextStyle(fontSize: 15.0, color: ink, fontWeight: FontWeight.w400),
                    decoration: InputDecoration(
                      hintText: 'Message...',
                      hintStyle: TextStyle(fontSize: 15.0, color: inkMuted),
                      border: InputBorder.none,
                      isDense: true,
                      contentPadding: const EdgeInsets.symmetric(vertical: 10.0),
                    ),
                    onEditingComplete: () {},
                    onSubmitted: (_) => _sendText(),
                    onChanged: _handleMyTextChanged,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              LiquidGlassProminentButton(
                onTap: () {
                  HapticFeedback.lightImpact();
                  _sendText();
                },
                height: 42,
                borderRadius: 21,
                stretchLimit: 16.0,
                stretchIntensity: 0.28,
                padding: const EdgeInsets.symmetric(horizontal: 14),
                child: const IOSAnimatedIcon(
                  kind: IOSSymbolKind.send,
                  size: 18,
                  color: Colors.white,
                  active: true,
                  isDark: true,
                ),
              ),
            ],
          ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _showChatMenu({Rect? anchorRect}) async {
    _inputFocusNode.unfocus();
    _isChatMenuOpen.value = true;
    try {
      await showLiquidGlassContextMenu<void>(
        context: context,
        anchorRect: anchorRect,
        title: widget.peer.name,
        subtitle: 'Conversation actions',
        maxWidth: 270,
        morphFromIcon: CupertinoIcons.ellipsis_vertical,
        morphIconColor: LiquidGlassTheme.ink(context),
        actions: [
          LiquidGlassContextAction(
            label: 'Search in Chat',
            icon: CupertinoIcons.search,
            onTap: () {
              if (mounted) setState(() => _isSearching = true);
            },
          ),
          if (widget.storageService.settings.isPeerTrusted(widget.peer.id))
            LiquidGlassContextAction(
              label: 'Remove Trusted Device',
              subtitle: 'Ask before accepting future files',
              icon: CupertinoIcons.shield_slash,
              onTap: () async {
                widget.storageService.settings.untrustPeer(widget.peer.id);
                await widget.storageService.saveSettings();
                if (mounted) {
                  LiquidGlassToastController.instance.showInfo(
                    'Trust Removed',
                    subtitle: '${widget.peer.name} will ask before sending files',
                  );
                }
              },
            ),
          LiquidGlassContextAction(
            label: 'Clear Chat',
            icon: CupertinoIcons.trash,
            isDestructive: true,
            onTap: () => _confirmClearChat(anchorRect: anchorRect),
          ),
        ],
      );
    } finally {
      if (mounted) {
        _isChatMenuOpen.value = false;
      }
    }
  }

  void _showMessageOptions(ChatMessage message, {Rect? anchorRect}) {
    if (message.type == MessageType.call) return;

    final snippet = message.type == MessageType.file
        ? (message.fileName ?? 'File')
        : (message.isDeleted
            ? 'Deleted message'
            : (message.content.length > 64
                ? '${message.content.substring(0, 64)}...'
                : message.content));

    final foundLinks = (!message.isDeleted && message.type == MessageType.text)
        ? ChatMessage.findLinks(message.content)
        : const <({int start, int end, String url})>[];
    final firstHttpsUrl = foundLinks
        .map((l) => l.url)
        .where((u) => u.toLowerCase().startsWith('https://'))
        .firstOrNull;

    showLiquidGlassContextMenu<void>(
      context: context,
      anchorRect: anchorRect,
      topClearance: 72.0,
      accentColor: LiquidGlassTheme.systemRed,
      previewBuilder: (ctx) {
        final pInk = LiquidGlassTheme.ink(ctx);
        final pMuted = LiquidGlassTheme.inkMuted(ctx);
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              snippet,
              maxLines: 3,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.w600, color: pInk),
            ),
            const SizedBox(height: 4),
            Text(
              DateFormat('hh:mm a · dd MMM yyyy').format(message.timestamp),
              style: TextStyle(fontSize: 11.5, color: pMuted),
            ),
          ],
        );
      },
      actions: [
        if (!message.isDeleted)
          LiquidGlassContextAction(
            label: 'Reply',
            icon: CupertinoIcons.reply,
            onTap: () => _startReply(message),
          ),
        if (foundLinks.isNotEmpty)
          LiquidGlassContextAction(
            label: foundLinks.length == 1 ? 'Copy Link' : 'Copy Links (${foundLinks.length})',
            subtitle: foundLinks.first.url.length > 44
                ? '${foundLinks.first.url.substring(0, 44)}…'
                : foundLinks.first.url,
            icon: CupertinoIcons.link,
            onTap: () {
              final text = foundLinks.map((l) => l.url).join('\n');
              Clipboard.setData(ClipboardData(text: text));
              if (mounted) {
                LiquidGlassToastController.instance.showSuccess(
                  foundLinks.length == 1 ? 'Link Copied' : 'Links Copied',
                  subtitle: foundLinks.length == 1
                      ? foundLinks.first.url
                      : '${foundLinks.length} links copied to clipboard',
                );
              }
            },
          ),
        if (firstHttpsUrl != null)
          LiquidGlassContextAction(
            label: 'Open Link',
            icon: CupertinoIcons.arrow_up_right_square,
            onTap: () => unawaited(NativeAudioService.openExternalUrl(firstHttpsUrl)),
          ),
        if (!message.isDeleted)
          LiquidGlassContextAction(
            label: message.type == MessageType.file ? 'Copy File Name' : 'Copy Text',
            icon: CupertinoIcons.doc_on_doc,
            onTap: () {
              final textToCopy = message.type == MessageType.file
                  ? (message.relativePath ?? message.fileName ?? '')
                  : message.content;
              if (textToCopy.isNotEmpty) {
                Clipboard.setData(ClipboardData(text: textToCopy));
                if (mounted) {
                  LiquidGlassToastController.instance.showSuccess(
                    'Copied',
                    subtitle: message.type == MessageType.file ? 'File name copied' : 'Message copied to clipboard',
                  );
                }
              }
            },
          ),
        LiquidGlassContextAction(
          label: 'Delete for me',
          icon: CupertinoIcons.trash,
          isDestructive: true,
          onTap: () => _deleteForMe(message),
        ),
        if (message.isMe && !message.isDeleted)
          LiquidGlassContextAction(
            label: 'Delete for everyone',
            subtitle: 'Remove on peer device as well',
            icon: CupertinoIcons.delete_solid,
            isDestructive: true,
            onTap: () => _deleteForEveryone(message),
          ),
      ],
      cancelLabel: 'Cancel',
    );
  }

  Future<void> _deleteForMe(ChatMessage message) async {
    _messageKeys.remove(message.id);
    setState(() {
      _messages.removeWhere((m) => m.id == message.id);
    });
    await widget.storageService.deleteMessage(widget.peer.id, message.id);
    if (mounted) {
      LiquidGlassToastController.instance.showInfo(
        'Message Deleted',
        subtitle: 'Removed from this device',
      );
    }
  }

  Future<void> _deleteForEveryone(ChatMessage message) async {
    setState(() {
      message.isDeleted = true;
      message.content = '🚫 This message was deleted';
    });
    await widget.storageService.markMessageDeletedForEveryone(widget.peer.id, message.id);
    final success = await widget.transferService.sendDeleteMessage(
      peer: widget.peer,
      messageId: message.id,
    );
    if (mounted) {
      LiquidGlassToastController.instance.showSuccess(
        success ? 'Deleted for Everyone' : 'Deleted Locally',
        subtitle: success ? 'Removed on both devices' : 'Peer will sync once online',
      );
    }
  }

  void _confirmClearChat({Rect? anchorRect}) {
    showLiquidGlassContextMenu<void>(
      context: context,
      anchorRect: anchorRect,
      topClearance: 72.0,
      accentColor: LiquidGlassTheme.systemRed,
      title: 'Clear Chat?',
      subtitle: 'All messages in this chat will be deleted permanently from this device.',
      actions: [
        LiquidGlassContextAction(
          label: 'Clear Chat',
          icon: CupertinoIcons.trash_fill,
          isDestructive: true,
          onTap: () async {
            setState(() {
              _messages.clear();
              _messageKeys.clear();
            });
            await widget.storageService.clearChat(widget.peer.id);
            if (mounted) {
              LiquidGlassToastController.instance.showSuccess(
                'Chat Cleared',
                subtitle: 'Messages erased from this device',
              );
            }
          },
        ),
      ],
      cancelLabel: 'Cancel',
    );
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _outboxResendTimer?.cancel();
    widget.networkService?.removeListener(_onNetworkChanged);
    if (identical(widget.transferService.onTransferQueueChanged, _onTransferQueueChanged)) {
      widget.transferService.onTransferQueueChanged = _prevQueueChanged;
    }
    _myTypingDebounceTimer?.cancel();
    _peerTypingFallbackTimer?.cancel();
    _highlightTimer?.cancel();
    _typingSub?.cancel();
    if (_amTyping) {
      widget.transferService.sendTypingStatus(
        peer: widget.peer,
        isTyping: false,
      );
    }
    ActiveChatTracker.exit(_activeChatToken);
    _activeChatToken = null;
    _msgSub?.cancel();
    _fileSub?.cancel();
    _fileProgressSub?.cancel();
    _fileCancelSub?.cancel();
    _receiptSub?.cancel();
    _deleteSub?.cancel();
    _textController.dispose();
    _inputFocusNode.dispose();
    _searchController.dispose();
    _scrollController.dispose();
    _isChatMenuOpen.dispose();
    super.dispose();
  }
}
