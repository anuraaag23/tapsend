import 'dart:async';
import 'dart:io';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:intl/intl.dart';
import 'package:uuid/uuid.dart';
import '../../models/chat_message.dart';
import '../../models/peer_device.dart';
import '../../services/call_service.dart';
import '../../services/hybrid_ble_service.dart';
import '../../services/local_server.dart';
import '../../services/native_audio_service.dart';
import '../../services/network_service.dart';
import '../../services/security_service.dart';
import '../../services/storage_service.dart';
import '../../services/transfer_service.dart';
import '../../services/notification_service.dart';
import '../../services/active_chat_tracker.dart';
import '../../services/active_transfer_tracker.dart';
import '../../theme/clay_theme.dart';
import '../../theme/glass_scene.dart';
import '../../theme/ios_animated_icons.dart';
import '../../theme/liquid_glass_dock.dart';
import '../../theme/liquid_glass_surface.dart';
import '../../theme/liquid_glass_theme.dart';
import '../../theme/rubber_elastic.dart';
import '../../theme/responsive_layout.dart';
import '../widgets/device_tile.dart';
import '../widgets/liquid_glass_context_menu.dart';
import '../widgets/liquid_glass_toast_overlay.dart';
import '../widgets/radar_pulse.dart';
import 'call_screen.dart';
import 'chat_screen.dart';
import 'radar_screen.dart';
import 'settings_screen.dart';

class HomeScreen extends StatefulWidget {
  final StorageService storageService;
  final NetworkService networkService;
  final LocalServer localServer;
  final TransferService transferService;
  final CallService callService;
  final HybridBleService? bleService;
  final SecurityService? securityService;
  final StreamController<ChatMessage> incomingMessageStream;
  final StreamController<ChatMessage> incomingFileStream;
  final StreamController<dynamic>? incomingReceiptStream;
  final StreamController<Map<String, String>>? incomingDeleteStream;
  final StreamController<Map<String, dynamic>>? incomingFileProgressStream;
  final StreamController<dynamic>? incomingFileCancelStream;
  final StreamController<Map<String, dynamic>>? incomingTypingStream;
  final Stream<String>? notificationOpenChatStream;
  final VoidCallback? onThemeChanged;

  const HomeScreen({
    super.key,
    required this.storageService,
    required this.networkService,
    required this.localServer,
    required this.transferService,
    required this.callService,
    this.bleService,
    this.securityService,
    required this.incomingMessageStream,
    required this.incomingFileStream,
    this.incomingReceiptStream,
    this.incomingDeleteStream,
    this.incomingFileProgressStream,
    this.incomingFileCancelStream,
    this.incomingTypingStream,
    this.notificationOpenChatStream,
    this.widgetActionStream,
    this.onThemeChanged,
  });

  final Stream<String>? widgetActionStream;

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> with SingleTickerProviderStateMixin {
  static final DateFormat _timeFmt = DateFormat('hh:mm a');
  int _mobileTabIndex = 0;
  final ValueNotifier<double> _dockMinimizedNotifier = ValueNotifier<double>(0.0);
  final ValueNotifier<bool> _tabTransitioningNotifier = ValueNotifier<bool>(false);
  Timer? _tabScanTimer;
  late AnimationController _rotateController;
  final Map<String, List<ChatMessage>> _conversations = {};
  PeerDevice? _selectedDesktopPeer;

  final Set<String> _loadedPeerIds = {};
  StreamSubscription<ChatMessage>? _msgSub;
  StreamSubscription<ChatMessage>? _fileSub;
  StreamSubscription<dynamic>? _receiptSub;
  StreamSubscription<Map<String, String>>? _deleteSub;
  StreamSubscription<String>? _notifOpenSub;
  StreamSubscription<String>? _widgetActionSub;
  StreamSubscription<String>? _storageMsgsSub;
  void Function(PeerDevice peer)? _prevCameOnline;
  void Function(Map<String, dynamic> payload)? _prevSharedContent;
  bool _isPullingSharedContent = false;
  bool _isShowingSharePicker = false;

  void _loadPeerConversation(String peerId) {
    if (_loadedPeerIds.contains(peerId)) return;
    _loadedPeerIds.add(peerId);
    widget.storageService.loadMessages(peerId).then((msgs) {
      if (!mounted ||
          msgs.isEmpty ||
          widget.storageService.isChatHidden(peerId) ||
          !_loadedPeerIds.contains(peerId)) {
        return;
      }
      setState(() {
        final existing = _conversations[peerId] ?? [];
        final map = {for (final m in existing) m.id: m};
        for (final m in msgs) {
          map[m.id] = m;
        }
        final merged = map.values.toList()..sort((a, b) => a.timestamp.compareTo(b.timestamp));
        _conversations[peerId] = merged;
      });
    });
  }

  void _reloadPeerConversation(String peerId) {
    if (!mounted || peerId.isEmpty) return;
    _loadedPeerIds.add(peerId);
    widget.storageService.loadMessages(peerId).then((msgs) {
      if (!mounted) return;
      if (widget.storageService.isChatHidden(peerId) || msgs.isEmpty) {
        if (_conversations.containsKey(peerId)) {
          setState(() => _conversations.remove(peerId));
        }
        return;
      }
      setState(() {
        msgs.sort((a, b) => a.timestamp.compareTo(b.timestamp));
        _conversations[peerId] = msgs;
      });
    });
  }

  @override
  void initState() {
    super.initState();
    _rotateController = AnimationController(
      duration: const Duration(milliseconds: 900),
      vsync: this,
    );

    // Listen to call and storage events
    widget.callService.addListener(_onCallStateChanged);
    widget.storageService.addListener(_onStorageChanged);
    _storageMsgsSub = widget.storageService.messagesChangedStream.listen(_reloadPeerConversation);
    widget.networkService.setRadarRealtimeActive(true, owner: 'home_fg');

    // Preload conversations for existing peers and saved chats safely
    for (final peer in widget.networkService.peers) {
      _loadPeerConversation(peer.id);
    }
    for (final peerId in widget.storageService.getChatPeerIds()) {
      _loadPeerConversation(peerId);
    }

    widget.networkService.addListener(_onNetworkServiceChanged);
    _prevCameOnline = widget.networkService.onPeerCameOnline;
    widget.networkService.onPeerCameOnline = _handlePeerCameOnline;
    widget.networkService.onPeerConflictEvicted = _handlePeerConflictEvicted;
    widget.networkService.onPeerWentOffline = _handlePeerWentOffline;

    // Listen to incoming messages for conversation list updates
    _msgSub = widget.incomingMessageStream.stream.listen((msg) {
      _handleIncomingMessage(msg);
    });

    _fileSub = widget.incomingFileStream.stream.listen((msg) {
      _handleIncomingMessage(msg);
    });

    _receiptSub = widget.incomingReceiptStream?.stream.listen((data) {
      final readerId = (data is Map) ? data['readerId'] as String? : data.toString();
      final ids = (data is Map) ? (data['messageIds'] as List<dynamic>?)?.map((e) => e.toString()).toSet() : null;

      if (mounted && readerId != null) {
        final list = _conversations[readerId];
        if (list != null) {
          setState(() {
            for (final m in list) {
              if (m.isMe && m.status == MessageStatus.delivered) {
                if (ids == null || ids.isEmpty || ids.contains(m.id)) {
                  m.status = MessageStatus.read;
                }
              }
            }
          });
        }
      }
    });

    _deleteSub = widget.incomingDeleteStream?.stream.listen((data) {
      final peerId = data['peerId'];
      final messageId = data['messageId'];
      if (peerId != null && messageId != null && _conversations.containsKey(peerId)) {
        for (final m in _conversations[peerId]!) {
          if (m.id == messageId) {
            m.isDeleted = true;
            m.content = '🚫 This message was deleted';
            break;
          }
        }
        if (mounted) setState(() {});
      }
    });

    _notifOpenSub = widget.notificationOpenChatStream?.listen(_openChatByPeerId);
    _widgetActionSub = widget.widgetActionStream?.listen((action) {
      if (!mounted) return;
      if (action == 'radar') {
        if (ResponsiveLayout.isWide(context)) {
          setState(() {
            _selectedDesktopPeer = null;
            ActiveChatTracker.activePeerId = null;
          });
        } else {
          setState(() => _mobileTabIndex = 1);
          _dockMinimizedNotifier.value = 0.0;
        }
      } else if (action == 'chats') {
        if (!ResponsiveLayout.isWide(context)) {
          setState(() => _mobileTabIndex = 0);
        }
      }
    });

    _prevSharedContent = NativeAudioService.onSharedContentReceived;
    NativeAudioService.onSharedContentReceived = _handleSharedContent;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      unawaited(_pullPendingSharedContent());
    });
  }

  void _handleSharedContent(Map<String, dynamic> _) {
    unawaited(_pullPendingSharedContent());
  }

  Future<void> _pullPendingSharedContent() async {
    if (!mounted || _isPullingSharedContent || _isShowingSharePicker) return;
    _isPullingSharedContent = true;
    try {
      final payload = await NativeAudioService.consumePendingSharedContent();
      if (!mounted || payload == null) return;
      await _presentSharePeerPicker(payload);
    } finally {
      _isPullingSharedContent = false;
    }
  }

  List<PeerDevice> _collectShareablePeers() {
    final map = <String, PeerDevice>{};
    for (final p in widget.networkService.peers) {
      if (p.hasApp && !widget.networkService.isSelfDevice(p)) {
        map[p.id] = p;
      }
    }
    for (final p in widget.storageService.getKnownPeersSync()) {
      if (p.hasApp && !widget.networkService.isSelfDevice(p) && !map.containsKey(p.id)) {
        map[p.id] = p;
      }
    }
    final list = map.values.toList();
    list.sort((a, b) {
      final aReach = widget.networkService.isPeerReachableNow(a);
      final bReach = widget.networkService.isPeerReachableNow(b);
      if (aReach && !bReach) return -1;
      if (!aReach && bReach) return 1;
      return a.name.toLowerCase().compareTo(b.name.toLowerCase());
    });
    return list;
  }

  Future<void> _presentSharePeerPicker(Map<String, dynamic> payload) async {
    if (!mounted || _isShowingSharePicker) return;
    final kind = payload['kind']?.toString() ?? '';
    String? sharedText;
    final sharedFiles = <({String uri, String name, int size})>[];

    if (kind == 'text') {
      final raw = payload['text']?.toString() ?? '';
      final trimmed = raw.length > 16384 ? raw.substring(0, 16384) : raw;
      if (trimmed.trim().isEmpty) return;
      sharedText = trimmed;
    } else if (kind == 'files') {
      final rawFiles = payload['files'];
      if (rawFiles is List) {
        for (final entry in rawFiles.take(100)) {
          if (entry is! Map) continue;
          final path = entry['path']?.toString().trim() ?? '';
          if (!path.startsWith('content://')) continue;
          final rawName = entry['name']?.toString().trim() ?? '';
          final safeName = rawName.isNotEmpty
              ? LocalServer.sanitizeFileName(rawName)
              : 'shared_file_${sharedFiles.length + 1}';
          final size = (entry['size'] as num?)?.toInt() ?? 0;
          sharedFiles.add((uri: path, name: safeName, size: size < 0 ? 0 : size));
        }
      }
      if (sharedFiles.isEmpty) return;
    } else {
      return;
    }

    final peers = _collectShareablePeers();
    if (peers.isEmpty) {
      LiquidGlassToastController.instance.showInfo(
        'No Devices Found',
        subtitle: 'Open Tap Send on a nearby device and try sharing again',
      );
      return;
    }

    final subtitle = sharedText != null
        ? (sharedText.replaceAll('\n', ' ').trim().length > 48
            ? '${sharedText.replaceAll('\n', ' ').trim().substring(0, 48)}…'
            : sharedText.replaceAll('\n', ' ').trim())
        : (sharedFiles.length == 1
            ? sharedFiles.first.name
            : '${sharedFiles.length} files');

    _isShowingSharePicker = true;
    try {
      await showLiquidGlassContextMenu<void>(
        context: context,
        title: 'Share with Tap Send',
        subtitle: subtitle,
        accentColor: LiquidGlassTheme.accentInk(context),
        actions: [
          for (final peer in peers.take(12))
            LiquidGlassContextAction(
              label: peer.name,
              icon: peer.platformIcon,
              subtitle: widget.networkService.isPeerReachableOnWifi(peer)
                  ? 'On Wi-Fi'
                  : (peer.isBleOnline ? 'BLE Mesh' : 'Offline · Tap to send'),
              onTap: () {
                if (sharedText != null) {
                  unawaited(_sendSharedTextToPeer(peer, sharedText));
                } else {
                  unawaited(_sendSharedFilesToPeer(peer, sharedFiles));
                }
              },
            ),
        ],
      );
    } finally {
      _isShowingSharePicker = false;
    }
  }

  Future<void> _sendSharedTextToPeer(PeerDevice peer, String text) async {
    if (!mounted) return;
    await widget.storageService.unhideChatPeer(peer.id);
    if (mounted) {
      _openChat(peer, ResponsiveLayout.isWide(context));
    }
    try {
      final sent = await widget.transferService.sendTextMessage(
        peer: peer,
        content: text,
      );
      await widget.storageService.updateMessages(peer.id, (existing) {
        final idx = existing.indexWhere((m) => m.id == sent.id);
        if (idx != -1) {
          existing[idx] = sent;
        } else {
          existing.add(sent);
        }
        return true;
      });
      if (mounted) {
        if (sent.status == MessageStatus.delivered ||
            sent.status == MessageStatus.sent ||
            sent.status == MessageStatus.read) {
          LiquidGlassToastController.instance.showSuccess(
            'Shared with ${peer.name}',
            subtitle: sent.transport == 'ble' ? 'Queued over BLE Mesh' : 'Message sent',
          );
        } else {
          LiquidGlassToastController.instance.showError(
            'Share Failed',
            subtitle: sent.cancelReason ?? 'Could not reach ${peer.name}',
          );
        }
      }
    } catch (e) {
      if (mounted) {
        LiquidGlassToastController.instance.showError(
          'Share Failed',
          subtitle: '$e',
        );
      }
    }
  }

  Future<void> _sendSharedFilesToPeer(
    PeerDevice peer,
    List<({String uri, String name, int size})> files,
  ) async {
    if (!mounted) return;
    await widget.storageService.unhideChatPeer(peer.id);
    if (mounted) {
      _openChat(peer, ResponsiveLayout.isWide(context));
      LiquidGlassToastController.instance.showInfo(
        files.length == 1 ? 'Sending ${files.first.name}' : 'Sending ${files.length} files',
        subtitle: 'Sharing with ${peer.name}',
      );
    }

    for (final item in files) {
      final messageId = const Uuid().v4();
      final pendingMsg = ChatMessage(
        id: messageId,
        senderId: widget.storageService.settings.deviceId,
        senderName: widget.storageService.settings.deviceName,
        receiverId: peer.id,
        type: MessageType.file,
        content: item.name,
        fileName: item.name,
        fileSize: item.size,
        filePath: item.uri,
        timestamp: DateTime.now(),
        isMe: true,
        status: MessageStatus.sending,
        transferProgress: 0.01,
        isRead: true,
      );
      await widget.storageService.updateMessages(peer.id, (existing) {
        if (existing.any((m) => m.id == messageId)) return false;
        existing.add(pendingMsg);
        return true;
      });
      ActiveTransferTracker.updateProgress(
        messageId: messageId,
        peerId: peer.id,
        fileName: item.name,
        fileSize: item.size,
        filePath: item.uri,
        isUpload: true,
        progress: 0.01,
        speed: '',
      );
      unawaited(() async {
        try {
          final sent = await widget.transferService.sendFile(
            peer: peer,
            file: File(item.uri),
            originalFileName: item.name,
            knownFileSize: item.size > 0 ? item.size : null,
            messageId: messageId,
            onProgress: (progress, speedStr, timeRemaining) {
              ActiveTransferTracker.updateProgress(
                messageId: messageId,
                peerId: peer.id,
                fileName: item.name,
                fileSize: item.size,
                filePath: item.uri,
                isUpload: true,
                progress: progress,
                speed: speedStr,
                timeRemaining: timeRemaining,
              );
            },
          );
          await widget.storageService.updateMessages(peer.id, (updated) {
            final idx = updated.indexWhere((m) => m.id == messageId);
            if (idx != -1) {
              updated[idx] = sent;
            } else {
              updated.add(sent);
            }
            return true;
          });
          if (sent.status == MessageStatus.delivered) {
            ActiveTransferTracker.markCompleted(messageId);
          } else if (sent.status == MessageStatus.cancelled) {
            ActiveTransferTracker.markCancelled(
              messageId,
              reason: sent.cancelReason ?? 'Cancelled',
            );
          } else {
            ActiveTransferTracker.markFailed(
              messageId,
              reason: sent.cancelReason ?? 'Failed',
            );
            if (mounted) {
              LiquidGlassToastController.instance.showError(
                'Failed to Send ${item.name}',
                subtitle: sent.cancelReason ?? 'Transfer interrupted',
              );
            }
          }
        } catch (e) {
          ActiveTransferTracker.markFailed(messageId, reason: 'Failed');
          if (mounted) {
            LiquidGlassToastController.instance.showError(
              'Failed to Send ${item.name}',
              subtitle: '$e',
            );
          }
        }
      }());
    }
  }

  void _openChatByPeerId(String peerId) {
    if (!mounted || peerId.isEmpty) return;
    PeerDevice? target = widget.networkService.findPeerById(peerId);
    if (target == null) {
      for (final p in widget.storageService.getKnownPeersSync()) {
        if (p.id == peerId) {
          target = p;
          break;
        }
      }
    }
    if (target == null) {
      final conv = _conversations[peerId];
      String fallbackName = 'Peer';
      if (conv != null) {
        for (final m in conv.reversed) {
          if (!m.isMe && m.senderName.trim().isNotEmpty) {
            fallbackName = m.senderName.trim();
            break;
          }
        }
      }
      target = PeerDevice(
        id: peerId,
        name: fallbackName,
        ip: '',
        port: widget.storageService.settings.httpPort,
        platform: 'unknown',
        lastSeen: DateTime.fromMillisecondsSinceEpoch(0),
        hasApp: true,
      );
    }

    Navigator.of(context).popUntil((r) => r.isFirst);
    final isWide = ResponsiveLayout.isWide(context);
    if (!isWide && _mobileTabIndex != 0) {
      setState(() {
        _mobileTabIndex = 0;
      });
      _dockMinimizedNotifier.value = 0.0;
    }
    if (ActiveChatTracker.activePeerId == target.id && !isWide) {
      return;
    }
    _openChat(target, isWide);
  }

  void _handlePeerCameOnline(PeerDevice peer) {
    _prevCameOnline?.call(peer);
    _loadPeerConversation(peer.id);
    if (mounted) setState(() {});
  }

  void _handlePeerConflictEvicted(String evictedId) {
    if (mounted) setState(() {});
  }

  void _handlePeerWentOffline(String peerId) {
    if (mounted) setState(() {});
  }

  bool _isRefreshing = false;
  void _triggerRefreshAnimation({bool forceScan = true}) {
    if (_isRefreshing) return;
    setState(() => _isRefreshing = true);
    HapticFeedback.mediumImpact();
    _rotateController.repeat();
    LiquidGlassToastController.instance.showInfo(
      'Scanning Network',
      subtitle: 'Checking Wi-Fi LAN & Bluetooth mesh',
    );
    widget.networkService.broadcastNow();
    widget.networkService.scanSubnetForWifiDevices(force: forceScan);
    if (widget.storageService.settings.isBluetoothHybridEnabled) {
      widget.bleService?.broadcastAnnouncement(localIp: widget.networkService.myLocalIp);
    }
    Future.delayed(const Duration(milliseconds: 300), () {
      if (mounted) widget.networkService.broadcastNow();
    });
    Future.delayed(const Duration(milliseconds: 1200), () {
      if (mounted) {
        _rotateController.stop();
        _rotateController.reset();
        setState(() => _isRefreshing = false);
      }
    });
  }

  void _toggleQuickTheme() {
    HapticFeedback.selectionClick();
    final isCurrentlyDark = LiquidGlassTheme.isDark(context);
    widget.storageService.settings.themeMode = isCurrentlyDark ? 'light' : 'dark';
    widget.storageService.saveSettings();
    widget.onThemeChanged?.call();
    setState(() {});
  }

  String? _lastHeaderIp;
  bool? _lastHeaderWifi;
  int _lastKnownPeerCount = -1;

  void _onNetworkServiceChanged() {
    if (!mounted) return;
    for (final peer in widget.networkService.peers) {
      if (!_loadedPeerIds.contains(peer.id)) {
        _loadPeerConversation(peer.id);
      }
    }
    final ip = widget.networkService.myLocalIp;
    final wifi = widget.networkService.isWifiConnected;
    final cnt = widget.networkService.peers.length;
    if (ip != _lastHeaderIp || wifi != _lastHeaderWifi || cnt != _lastKnownPeerCount) {
      _lastHeaderIp = ip;
      _lastHeaderWifi = wifi;
      _lastKnownPeerCount = cnt;
      setState(() {});
    }
  }

  @override
  void dispose() {
    widget.networkService.setRadarRealtimeActive(false, owner: 'home_fg');
    _msgSub?.cancel();
    _fileSub?.cancel();
    _receiptSub?.cancel();
    _deleteSub?.cancel();
    _notifOpenSub?.cancel();
    _widgetActionSub?.cancel();
    _storageMsgsSub?.cancel();
    if (identical(widget.networkService.onPeerCameOnline, _handlePeerCameOnline)) {
      widget.networkService.onPeerCameOnline = _prevCameOnline;
    }
    if (identical(widget.networkService.onPeerConflictEvicted, _handlePeerConflictEvicted)) {
      widget.networkService.onPeerConflictEvicted = null;
    }
    if (identical(widget.networkService.onPeerWentOffline, _handlePeerWentOffline)) {
      widget.networkService.onPeerWentOffline = null;
    }
    if (identical(NativeAudioService.onSharedContentReceived, _handleSharedContent)) {
      NativeAudioService.onSharedContentReceived = _prevSharedContent;
    }
    _tabScanTimer?.cancel();
    _rotateController.dispose();
    _dockMinimizedNotifier.dispose();
    _tabTransitioningNotifier.dispose();
    widget.networkService.removeListener(_onNetworkServiceChanged);
    widget.callService.removeListener(_onCallStateChanged);
    widget.storageService.removeListener(_onStorageChanged);
    super.dispose();
  }

  void _onStorageChanged() {
    if (mounted) setState(() {});
  }

  void _onCallStateChanged() {
    if (mounted) setState(() {});
  }

  void _handleIncomingMessage(ChatMessage msg) {
    if (!mounted) return;
    widget.storageService.unhideChatPeer(msg.senderId);
    setState(() {
      final list = _conversations[msg.senderId] ?? [];
      final idx = list.indexWhere((m) => m.id == msg.id);
      if (idx != -1) {
        list[idx] = msg;
      } else {
        list.add(msg);
      }
      _conversations[msg.senderId] = list;
    });

    // LiquidGlassPushOverlay handles rich incoming file banners with Open File / View Chat actions.
  }

  void _openChat(PeerDevice peer, bool isWideScreen) {
    if (!peer.hasApp) {
      _showNonAppDeviceInfo(peer);
      return;
    }

    // Dismiss notifications for this peer immediately when chat is opened
    NotificationService().cancelPeerNotifications(peer.id);

    // Clear unread badge and send read receipt for newly read messages
    final conv = _conversations[peer.id];
    if (conv != null) {
      final unreadIds = <String>[];
      for (final m in conv) {
        if (!m.isMe && !m.isRead) {
          m.isRead = true;
          unreadIds.add(m.id);
        }
      }
      if (unreadIds.isNotEmpty) {
        widget.storageService.saveMessages(peer.id, conv);
        widget.transferService.sendReadReceipt(peer: peer, messageIds: unreadIds);
        setState(() {});
      }
    }

    if (isWideScreen) {
      setState(() {
        _selectedDesktopPeer = peer;
        ActiveChatTracker.activePeerId = peer.id;
      });
    } else {
      ActiveChatTracker.isHomeScreenVisible = false;
      ActiveChatTracker.activePeerId = peer.id;
      Navigator.push(
        context,
        LiquidGlassPageRoute(
          builder: (_) => ChatScreen(
            peer: peer,
            networkService: widget.networkService,
            storageService: widget.storageService,
            transferService: widget.transferService,
            callService: widget.callService,
            localServer: widget.localServer,
            incomingMessageStream: widget.incomingMessageStream.stream,
            incomingFileStream: widget.incomingFileStream.stream,
            incomingReceiptStream: widget.incomingReceiptStream?.stream,
            incomingDeleteStream: widget.incomingDeleteStream?.stream,
            incomingFileProgressStream: widget.incomingFileProgressStream?.stream,
            incomingFileCancelStream: widget.incomingFileCancelStream?.stream,
            incomingTypingStream: widget.incomingTypingStream?.stream,
          ),
        ),
      ).then((navResult) {
        ActiveChatTracker.isHomeScreenVisible = true;
        if (ActiveChatTracker.activePeerId == peer.id) {
          ActiveChatTracker.activePeerId = null;
        }
        widget.storageService.loadMessages(peer.id).then((msgs) {
          if (mounted) {
            setState(() {
              _conversations[peer.id] = msgs;
              if (navResult == 'go_radar') {
                _mobileTabIndex = 1;
                _dockMinimizedNotifier.value = 0.0;
              }
            });
          }
        });
      });
    }
  }

  void _openRadarScreen() {
    HapticFeedback.lightImpact();
    Navigator.push(
      context,
      LiquidGlassPageRoute(
        builder: (_) => RadarScreen(
          networkService: widget.networkService,
          storageService: widget.storageService,
          transferService: widget.transferService,
          callService: widget.callService,
          bleService: widget.bleService,
          localServer: widget.localServer,
          incomingMessageStream: widget.incomingMessageStream.stream,
          incomingFileStream: widget.incomingFileStream.stream,
          incomingReceiptStream: widget.incomingReceiptStream?.stream,
          incomingDeleteStream: widget.incomingDeleteStream?.stream,
          incomingFileProgressStream: widget.incomingFileProgressStream?.stream,
          incomingFileCancelStream: widget.incomingFileCancelStream?.stream,
          incomingTypingStream: widget.incomingTypingStream?.stream,
        ),
      ),
    ).then((_) {
      if (mounted) setState(() {});
    });
  }

  void _showNonAppDeviceInfo(PeerDevice device, {Rect? anchorRect}) {
    showLiquidGlassNonAppDeviceMenu(
      context: context,
      anchorRect: anchorRect,
      icon: device.platformIcon,
      deviceName: device.name,
      ip: device.ip,
      mac: device.mac,
      onRename: () => _showRenameDialog(device),
      onProbeAgain: _triggerRefreshAnimation,
      onIpCopied: (copied) {
        if (mounted) {
          LiquidGlassToastController.instance.showSuccess(
            'Copied IP Address',
            subtitle: copied,
          );
        }
      },
    );
  }

  Future<void> _showRenameDialog(PeerDevice device) async {
    final result = await showLiquidGlassDeviceCustomizeDialog(
      context,
      initialName: device.name,
      initialIconKey: device.customIcon,
      autoIcon: device.autoPlatformIcon,
      title: 'Rename Device',
      placeholder: 'Enter device nickname',
    );
    if (result != null) {
      widget.networkService.updatePeerCustomization(
        device,
        name: result.name,
        iconKey: result.iconKey,
      );
      if (mounted) setState(() {});
    }
  }

  void _startCall(PeerDevice peer) {
    widget.callService.initiateCall(peer);
    Navigator.push(
      context,
      LiquidGlassPageRoute(
        settings: const RouteSettings(name: '/call'),
        builder: (_) => CallScreen(
          callService: widget.callService,
          peer: peer,
        ),
      ),
    );
  }

  ScrollPhysics get _platformScrollPhysics =>
      GlassLockableScrollPhysics.platform(bouncingOnIos: Platform.isIOS);

  void _handleBackToRadarOrBackground() {
    final isWideScreen = ResponsiveLayout.isWide(context);
    if (isWideScreen) {
      if (_selectedDesktopPeer != null) {
        setState(() {
          _selectedDesktopPeer = null;
          ActiveChatTracker.activePeerId = null;
        });
        return;
      }
    } else if (_mobileTabIndex != 1) {
      setState(() {
        _mobileTabIndex = 1;
      });
      _dockMinimizedNotifier.value = 0.0;
      _triggerRefreshAnimation(forceScan: false);
      return;
    }

    if (Platform.isAndroid) {
      NativeAudioService.moveAppToBackground();
    }
  }

  @override
  Widget build(BuildContext context) {
    final settings = widget.storageService.settings;
    final myIp = widget.networkService.myLocalIp ?? 'Discovering...';

    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, result) {
        if (didPop) return;
        _handleBackToRadarOrBackground();
      },
      child: LayoutBuilder(
        builder: (context, constraints) {
          final isWideScreen = ResponsiveLayout.isWide(context);
          if (!isWideScreen && _selectedDesktopPeer != null) {
            final stalePeerId = _selectedDesktopPeer!.id;
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (!mounted) return;
              if (_selectedDesktopPeer != null &&
                  !ResponsiveLayout.isWide(context)) {
                setState(() {
                  if (ActiveChatTracker.activePeerId == stalePeerId) {
                    ActiveChatTracker.activePeerId = null;
                  }
                  _selectedDesktopPeer = null;
                });
              }
            });
          }
          if (isWideScreen) {
            return _buildWideLayout(settings, myIp, constraints);
          }
          return _buildMobileLayout(settings, myIp);
        },
      ),
    );
  }

  int get _totalUnreadCount {
    var total = 0;
    for (final list in _conversations.values) {
      for (final m in list) {
        if (!m.isMe && !m.isRead) total++;
      }
    }
    return total;
  }

  // Mobile Screen Layout (< 640dp) with Floating iOS 27.3 Liquid Glass Dock
  Widget _buildMobileLayout(dynamic settings, String myIp) {
    final isDark = LiquidGlassTheme.isDark(context);
    final ink = LiquidGlassTheme.ink(context);
    final inkMuted = LiquidGlassTheme.inkMuted(context);
    final glass = widget.storageService.settings.glassStrength;
    final safeBottom = MediaQuery.paddingOf(context).bottom;
    final keyboardOpen = MediaQuery.viewInsetsOf(context).bottom > 0;
    final compact = MediaQuery.sizeOf(context).width < 375;
    final hPad = ResponsiveLayout.horizontalPadding(context);

    return Scaffold(
      backgroundColor: isDark ? LiquidGlassTheme.bgDark : LiquidGlassTheme.bgLight,
      body: GlassBackdropBoundary(
        captureRegion: (sceneSize) {
          final h = sceneSize.height;
          final top = (h - 172.0).clamp(0.0, h);
          return Rect.fromLTRB(0.0, top, sceneSize.width, h);
        },
        shouldCapture: () => !_tabTransitioningNotifier.value,
        maxPixelRatio: 1.0,
        minCaptureInterval: const Duration(milliseconds: 36),
        markDirtyOnPaint: false,
        captureTrigger: _mobileTabIndex * 100000 +
            (isDark ? 10000 : 0) +
            widget.networkService.peers.length * 10 +
            (keyboardOpen ? 1 : 0),
        // Floating iOS 27.3 Dock + Trailing Scan Pill (hidden when soft keyboard is open)
        overlay: keyboardOpen
            ? const SizedBox.shrink()
            : Positioned(
                left: 14,
                right: 14,
                bottom: safeBottom + 10,
                child: AnimatedBuilder(
            animation: Listenable.merge([widget.networkService, _dockMinimizedNotifier]),
            builder: (context, _) {
              return LiquidGlassDock(
                selectedIndex: _mobileTabIndex,
                glassStrength: glass,
                minimized: _mobileTabIndex == 0 ? _dockMinimizedNotifier.value : 0.0,
                onChanged: (idx) {
                  setState(() {
                    _mobileTabIndex = idx;
                  });
                  _dockMinimizedNotifier.value = 0.0;
                  _tabScanTimer?.cancel();
                  if (idx == 1) {
                    _tabScanTimer = Timer(const Duration(milliseconds: 240), () {
                      if (!mounted) return;
                      widget.networkService.broadcastNow();
                      widget.networkService.scanSubnetForWifiDevices(force: false);
                      if (widget.storageService.settings.isBluetoothHybridEnabled) {
                        widget.bleService?.broadcastAnnouncement(
                          localIp: widget.networkService.myLocalIp,
                        );
                      }
                    });
                  }
                },
                tabs: [
                  LiquidGlassDockTab(
                    label: 'Chats',
                    symbol: IOSSymbolKind.chats,
                    badgeCount: _totalUnreadCount,
                  ),
                  LiquidGlassDockTab(
                    label: 'Radar',
                    symbol: IOSSymbolKind.radar,
                    statusColor: widget.networkService.onlinePeers.isNotEmpty
                        ? LiquidGlassTheme.systemGreen
                        : null,
                  ),
                  const LiquidGlassDockTab(
                    label: 'Settings',
                    symbol: IOSSymbolKind.settings,
                  ),
                ],
                trailingActionIcon: IOSSymbolKind.radar,
                trailingActionLabel: 'Scan now',
                onTrailingAction: _triggerRefreshAnimation,
                isTrailingAnimating: _isRefreshing,
              );
            },
          ),
        ),
        child: LiquidGlassBackdropCanvas(
          child: LiquidGlassOverlayColumn(
              children: [
                // Floating Optical Liquid Glass Top Header Card
                SafeArea(
                  bottom: false,
                  child: Padding(
                    padding: EdgeInsets.fromLTRB(hPad, 8, hPad, 6),
                  child: LiquidGlassSurface(
                      borderRadius: 26,
                      glassStrength: glass,
                      liveBlur: false,
                      fillOpacity: isDark
                          ? (0.46 * glass).clamp(0.18, 0.72)
                          : (0.44 * glass).clamp(0.18, 0.74),
                      padding: EdgeInsets.fromLTRB(compact ? 12 : 14, 10, compact ? 12 : 14, 10),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Row(
                            children: [
                              Container(
                                width: compact ? 32 : 36,
                                height: compact ? 32 : 36,
                                decoration: BoxDecoration(
                                  shape: BoxShape.circle,
                                  gradient: const RadialGradient(
                                    center: Alignment(-0.25, -0.30),
                                    radius: 0.95,
                                    colors: [
                                      LiquidGlassTheme.emeraldSpruce,
                                      LiquidGlassTheme.darkPine,
                                      LiquidGlassTheme.midnightForest,
                                    ],
                                  ),
                                  border: Border.all(
                                    color: LiquidGlassTheme.mintMist.withValues(alpha: isDark ? 0.30 : 0.72),
                                    width: 1.4,
                                  ),
                                ),
                                child: Center(
                                  child: ClipOval(
                                    child: Padding(
                                      padding: const EdgeInsets.all(4.5),
                                      child: Image.asset(
                                        'assets/images/app_logo.png',
                                        fit: BoxFit.contain,
                                        filterQuality: FilterQuality.medium,
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                              const SizedBox(width: 11),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Text(
                                      settings.deviceName,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: compact ? 17 : 19,
                                        fontWeight: FontWeight.w800,
                                        color: ink,
                                        letterSpacing: -0.4,
                                      ),
                                    ),
                                    const SizedBox(height: 1),
                                    Row(
                                      children: [
                                        Container(
                                          width: 6.5,
                                          height: 6.5,
                                          decoration: BoxDecoration(
                                            color: widget.networkService.isWifiConnected
                                                ? LiquidGlassTheme.systemGreen
                                                : (settings.isBluetoothHybridEnabled
                                                    ? LiquidGlassTheme.systemCyan
                                                    : LiquidGlassTheme.systemOrange),
                                            shape: BoxShape.circle,
                                          ),
                                        ),
                                        const SizedBox(width: 5),
                                        Flexible(
                                          child: Text(
                                            widget.networkService.isWifiConnected
                                                ? 'Connected to Wi-Fi · $myIp'
                                                : (settings.isBluetoothHybridEnabled
                                                    ? 'Hybrid BLE Standby'
                                                    : 'Wi-Fi Offline'),
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(
                                              fontSize: 11.2,
                                              color: inkMuted,
                                              fontWeight: FontWeight.w600,
                                            ),
                                          ),
                                        ),
                                      ],
                                    ),
                                  ],
                                ),
                              ),
                              const SizedBox(width: 6),
                              LiquidGlassTapButton(
                                onTap: _toggleQuickTheme,
                                width: 38,
                                height: 38,
                                borderRadius: 19,
                                stretchLimit: 18.0,
                                stretchIntensity: 0.34,
                                semanticLabel: isDark ? 'Switch to light mode' : 'Switch to dark mode',
                                child: IOSAnimatedIcon(
                                  kind: IOSSymbolKind.themeMode,
                                  size: 19,
                                  color: LiquidGlassTheme.semanticInk(context, LiquidGlassTheme.systemOrange),
                                  active: isDark,
                                  isDark: isDark,
                                ),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                ),
              ),

                // Main Content Body with Scroll-Reactive Dock Minimization
                Expanded(
                  child: NotificationListener<ScrollNotification>(
                    onNotification: (notif) {
                      if (_mobileTabIndex == 0 &&
                          notif is ScrollUpdateNotification &&
                          notif.metrics.axis == Axis.vertical) {
                        if (notif.metrics.pixels <= 12.0) {
                          if (_dockMinimizedNotifier.value != 0.0) {
                            _dockMinimizedNotifier.value = 0.0;
                          }
                        } else {
                          final delta = notif.scrollDelta ?? 0.0;
                          if (delta.abs() > 0.5) {
                            final next = (_dockMinimizedNotifier.value + delta / 100.0)
                                .clamp(0.0, 0.85)
                                .toDouble();
                            if ((next - _dockMinimizedNotifier.value).abs() >= 0.01) {
                              _dockMinimizedNotifier.value = next;
                            }
                          }
                        }
                      }
                      return false;
                    },
                    child: _LiquidGlassTabStage(
                      index: _mobileTabIndex,
                      transitioningNotifier: _tabTransitioningNotifier,
                      children: [
                        RepaintBoundary(
                          child: TickerMode(
                            enabled: _mobileTabIndex == 0,
                            child: AnimatedBuilder(
                              animation: widget.networkService,
                              builder: (context, _) {
                                final peers = widget.networkService.peers;
                                return _buildChatsTab(peers, myIp, false);
                              },
                            ),
                          ),
                        ),
                        RepaintBoundary(
                          child: TickerMode(
                            enabled: _mobileTabIndex == 1,
                            child: RadarScreen(
                              networkService: widget.networkService,
                              storageService: widget.storageService,
                              transferService: widget.transferService,
                              callService: widget.callService,
                              bleService: widget.bleService,
                              localServer: widget.localServer,
                              incomingMessageStream: widget.incomingMessageStream.stream,
                              incomingFileStream: widget.incomingFileStream.stream,
                              incomingReceiptStream: widget.incomingReceiptStream?.stream,
                              incomingDeleteStream: widget.incomingDeleteStream?.stream,
                              incomingFileProgressStream: widget.incomingFileProgressStream?.stream,
                              incomingFileCancelStream: widget.incomingFileCancelStream?.stream,
                              incomingTypingStream: widget.incomingTypingStream?.stream,
                              embedInScaffold: false,
                              isActive: _mobileTabIndex == 1,
                            ),
                          ),
                        ),
                        RepaintBoundary(
                          child: TickerMode(
                            enabled: _mobileTabIndex == 2,
                            child: SettingsScreen(
                              storageService: widget.storageService,
                              networkService: widget.networkService,
                              bleService: widget.bleService,
                              securityService: widget.securityService,
                              onThemeChanged: () {
                                widget.onThemeChanged?.call();
                                if (mounted) setState(() {});
                              },
                              embedInScaffold: false,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
        ),
      ),
    );
  }

  Widget _buildModePill({
    required String label,
    required IconData icon,
    required Color color,
    required bool active,
    required VoidCallback onTap,
  }) {
    final isDark = LiquidGlassTheme.isDark(context);
    final inkColor = active
        ? LiquidGlassTheme.semanticInk(context, color)
        : LiquidGlassTheme.inkMuted(context);
    return RubberElasticTap(
      pressedScale: 0.90,
      rubberSquashRatio: 0.42,
      borderRadius: BorderRadius.circular(14),
      semanticLabel: label,
      onTap: () {
        HapticFeedback.selectionClick();
        onTap();
      },
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
        decoration: BoxDecoration(
          color: active
              ? color.withValues(alpha: isDark ? 0.20 : 0.13)
              : (isDark
                  ? Colors.white.withValues(alpha: 0.05)
                  : LiquidGlassTheme.obsidianBlack.withValues(alpha: 0.04)),
          borderRadius: BorderRadius.circular(14),
          border: Border.all(
            color: active
                ? color.withValues(alpha: isDark ? 0.52 : 0.34)
                : (isDark
                    ? Colors.white.withValues(alpha: 0.10)
                    : LiquidGlassTheme.obsidianBlack.withValues(alpha: 0.08)),
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 12.5, color: inkColor),
            const SizedBox(width: 5),
            Text(
              label,
              style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w700, color: inkColor),
            ),
          ],
        ),
      ),
    );
  }

  // Tablet & Desktop Dual-Pane Floating Liquid Glass Layout (>= 640dp)
  Widget _buildWideLayout(dynamic settings, String myIp, BoxConstraints constraints) {
    final isDark = LiquidGlassTheme.isDark(context);
    final ink = LiquidGlassTheme.ink(context);
    final inkMuted = LiquidGlassTheme.inkMuted(context);
    final glass = widget.storageService.settings.glassStrength;
    final screenWidth = constraints.maxWidth;
    final sidebarWidth = (screenWidth * 0.34).clamp(300.0, 410.0);

    return Scaffold(
      backgroundColor: isDark ? LiquidGlassTheme.bgDark : LiquidGlassTheme.bgLight,
      body: LiquidGlassBackdropCanvas(
        child: SafeArea(
          child: Padding(
            padding: const EdgeInsets.all(10.0),
            child: Row(
              children: [
                // Floating Translucent Sidebar Container (avoids nested BackdropFilter behind DeviceTiles)
                Container(
                  width: sidebarWidth,
                  decoration: BoxDecoration(
                    color: (isDark ? LiquidGlassTheme.surfaceDark : LiquidGlassTheme.mintMist)
                        .withValues(alpha: isDark ? 0.56 : 0.68),
                    borderRadius: BorderRadius.circular(28),
                    border: Border.all(
                      color: isDark
                          ? Colors.white.withValues(alpha: 0.16)
                          : Colors.white.withValues(alpha: 0.82),
                      width: 1.0,
                    ),
                    boxShadow: [
                      BoxShadow(
                        color: Colors.black.withValues(alpha: isDark ? 0.34 : 0.10),
                        blurRadius: 20,
                        offset: const Offset(0, 6),
                      ),
                    ],
                  ),
                  child: Column(
                      children: [
                        Padding(
                          padding: const EdgeInsets.fromLTRB(14, 14, 12, 10),
                          child: Row(
                            children: [
                              Container(
                                width: 34,
                                height: 34,
                                decoration: BoxDecoration(
                                  shape: BoxShape.circle,
                                  gradient: const RadialGradient(
                                    center: Alignment(-0.25, -0.30),
                                    radius: 0.95,
                                    colors: [
                                      LiquidGlassTheme.emeraldSpruce,
                                      LiquidGlassTheme.darkPine,
                                      LiquidGlassTheme.midnightForest,
                                    ],
                                  ),
                                  border: Border.all(
                                    color: LiquidGlassTheme.mintMist.withValues(alpha: isDark ? 0.30 : 0.72),
                                    width: 1.4,
                                  ),
                                ),
                                child: Center(
                                  child: ClipOval(
                                    child: Padding(
                                      padding: const EdgeInsets.all(4.5),
                                      child: Image.asset(
                                        'assets/images/app_logo.png',
                                        fit: BoxFit.contain,
                                        filterQuality: FilterQuality.medium,
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                              const SizedBox(width: 10),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Text(
                                      settings.deviceName,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(fontSize: 16.5, fontWeight: FontWeight.w800, color: ink),
                                    ),
                                    Text(
                                      widget.networkService.isWifiConnected
                                          ? 'Connected to Wi-Fi · $myIp'
                                          : (settings.isBluetoothHybridEnabled ? 'Hybrid BLE' : 'Offline'),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(fontSize: 11.2, fontWeight: FontWeight.w600, color: inkMuted),
                                    ),
                                  ],
                                ),
                              ),
                              LiquidGlassTapButton(
                                onTap: _toggleQuickTheme,
                                width: 34,
                                height: 34,
                                borderRadius: 17,
                                stretchLimit: 18.0,
                                stretchIntensity: 0.34,
                                semanticLabel: isDark ? 'Light mode' : 'Dark mode',
                                child: IOSAnimatedIcon(
                                  kind: IOSSymbolKind.themeMode,
                                  size: 16,
                                  color: LiquidGlassTheme.semanticInk(context, LiquidGlassTheme.systemOrange),
                                  active: isDark,
                                  isDark: isDark,
                                ),
                              ),
                              const SizedBox(width: 6),
                              LiquidGlassTapButton(
                                onTap: _openRadarScreen,
                                width: 34,
                                height: 34,
                                borderRadius: 17,
                                semanticLabel: 'Radar Scanner',
                                child: IOSAnimatedIcon(
                                  kind: IOSSymbolKind.radar,
                                  size: 16,
                                  color: LiquidGlassTheme.semanticInk(context, LiquidGlassTheme.systemGreen),
                                  active: true,
                                  animatePulse: _isRefreshing,
                                  isDark: isDark,
                                ),
                              ),
                              const SizedBox(width: 6),
                              LiquidGlassTapButton(
                                onTap: () {
                                  Navigator.push(
                                    context,
                                    LiquidGlassPageRoute(
                                      builder: (_) => SettingsScreen(
                                        storageService: widget.storageService,
                                        networkService: widget.networkService,
                                        bleService: widget.bleService,
                                        securityService: widget.securityService,
                                        onThemeChanged: widget.onThemeChanged,
                                      ),
                                    ),
                                  ).then((res) {
                                    if (!mounted) return;
                                    setState(() {
                                      if (res == 'go_radar') {
                                        _selectedDesktopPeer = null;
                                        ActiveChatTracker.activePeerId = null;
                                      }
                                    });
                                  });
                                },
                                width: 34,
                                height: 34,
                                borderRadius: 17,
                                semanticLabel: 'Settings',
                                child: IOSAnimatedIcon(
                                  kind: IOSSymbolKind.settings,
                                  size: 16,
                                  color: ink,
                                  isDark: isDark,
                                ),
                              ),
                            ],
                          ),
                        ),
                        Padding(
                          padding: const EdgeInsets.fromLTRB(12, 0, 12, 10),
                          child: SizedBox(
                            height: 30,
                            child: ListView(
                              scrollDirection: Axis.horizontal,
                              children: [
                                _buildModePill(
                                  label: settings.autoAcceptFiles ? 'Auto-Accept' : 'Ask Accept',
                                  icon: CupertinoIcons.arrow_down_circle_fill,
                                  color: settings.autoAcceptFiles ? LiquidGlassTheme.systemGreen : inkMuted,
                                  active: settings.autoAcceptFiles,
                                  onTap: () {
                                    settings.autoAcceptFiles = !settings.autoAcceptFiles;
                                    widget.storageService.saveSettings();
                                    setState(() {});
                                  },
                                ),
                                const SizedBox(width: 6),
                                _buildModePill(
                                  label: settings.autoAnswerCalls ? 'Auto-Answer' : 'Ring Calls',
                                  icon: CupertinoIcons.phone_fill_arrow_down_left,
                                  color: settings.autoAnswerCalls ? LiquidGlassTheme.systemBlue : inkMuted,
                                  active: settings.autoAnswerCalls,
                                  onTap: () {
                                    settings.autoAnswerCalls = !settings.autoAnswerCalls;
                                    widget.storageService.saveSettings();
                                    setState(() {});
                                  },
                                ),
                                const SizedBox(width: 6),
                                _buildModePill(
                                  label: settings.transportMode == 'hybrid'
                                      ? 'Hybrid BLE'
                                      : (settings.transportMode == 'bluetooth' ? 'BLE Only' : 'Wi-Fi'),
                                  icon: CupertinoIcons.bluetooth,
                                  color: settings.isBluetoothHybridEnabled ? LiquidGlassTheme.systemCyan : inkMuted,
                                  active: settings.isBluetoothHybridEnabled,
                                  onTap: () {
                                    Navigator.push(
                                      context,
                                      LiquidGlassPageRoute(
                                        builder: (_) => SettingsScreen(
                                          storageService: widget.storageService,
                                          networkService: widget.networkService,
                                          bleService: widget.bleService,
                                          securityService: widget.securityService,
                                          onThemeChanged: widget.onThemeChanged,
                                        ),
                                      ),
                                    ).then((res) {
                                      if (!mounted) return;
                                      setState(() {
                                        if (res == 'go_radar') {
                                          _selectedDesktopPeer = null;
                                          ActiveChatTracker.activePeerId = null;
                                        }
                                      });
                                    });
                                  },
                                ),
                              ],
                            ),
                          ),
                        ),
                        Expanded(
                          child: RepaintBoundary(
                            child: AnimatedBuilder(
                              animation: widget.networkService,
                              builder: (context, _) {
                                final peers = widget.networkService.peers;
                                return _buildChatsTab(peers, myIp, true);
                              },
                            ),
                          ),
                        ),
                        Padding(
                          padding: const EdgeInsets.fromLTRB(12, 6, 12, 12),
                          child: LiquidGlassProminentButton(
                            height: 46,
                            borderRadius: 23,
                            onTap: _triggerRefreshAnimation,
                            child: Row(
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                RotationTransition(
                                  turns: _rotateController,
                                  child: const Icon(CupertinoIcons.arrow_clockwise, color: LiquidGlassTheme.mintMist, size: 17),
                                ),
                                const SizedBox(width: 8),
                                Flexible(
                                  child: Text(
                                    _isRefreshing ? 'Scanning...' : 'Scan Network & Mesh',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(color: LiquidGlassTheme.mintMist, fontWeight: FontWeight.w800, fontSize: 13.5),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                const SizedBox(width: 12),
                // Main Workspace Pane
                Expanded(
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(28),
                    child: AnimatedSwitcher(
                      duration: const Duration(milliseconds: 240),
                      switchInCurve: const Cubic(0.26, 0.90, 0.24, 1.0),
                      switchOutCurve: Curves.easeInCubic,
                      transitionBuilder: (child, anim) => SlideTransition(
                        position: Tween<Offset>(
                          begin: const Offset(0.03, 0.0),
                          end: Offset.zero,
                        ).animate(anim),
                        child: RepaintBoundary(child: child),
                      ),
                      child: _selectedDesktopPeer != null
                          ? ChatScreen(
                              key: ValueKey('chat_${_selectedDesktopPeer!.id}'),
                              peer: _selectedDesktopPeer!,
                              networkService: widget.networkService,
                              storageService: widget.storageService,
                              transferService: widget.transferService,
                              callService: widget.callService,
                              localServer: widget.localServer,
                              incomingMessageStream: widget.incomingMessageStream.stream,
                              incomingFileStream: widget.incomingFileStream.stream,
                              incomingReceiptStream: widget.incomingReceiptStream?.stream,
                              incomingDeleteStream: widget.incomingDeleteStream?.stream,
                              incomingFileProgressStream: widget.incomingFileProgressStream?.stream,
                              incomingFileCancelStream: widget.incomingFileCancelStream?.stream,
                              incomingTypingStream: widget.incomingTypingStream?.stream,
                              onClose: () => setState(() {
                                _selectedDesktopPeer = null;
                                ActiveChatTracker.activePeerId = null;
                              }),
                            )
                          : LiquidGlassSurface(
                              key: const ValueKey('empty_radar'),
                              borderRadius: 28,
                              glassStrength: glass * 0.88,
                              liveBlur: false,
                              accentWetColor: LiquidGlassTheme.systemGreen,
                              child: Center(
                                child: SingleChildScrollView(
                                  padding: const EdgeInsets.all(28.0),
                                  child: AnimatedBuilder(
                                    animation: widget.networkService,
                                    builder: (context, _) {
                                      final myWideIp = widget.networkService.myLocalIp ?? '';
                                      final gwWideIp = widget.networkService.gatewayIp;
                                      final radarOnlinePeers = widget.networkService.onlinePeers
                                          .where((d) => !widget.networkService.isSelfDevice(d))
                                          .toList();
                                      final radarStandbyPeers = widget.networkService.peers
                                          .where((p) =>
                                              !widget.networkService.isSelfDevice(p) &&
                                              !widget.networkService.isPeerReachableNow(p) &&
                                              widget.networkService.isPeerReachableOnWifi(p) &&
                                              !radarOnlinePeers.any((o) => o.id == p.id))
                                          .toList();
                                      final radarPeers = <PeerDevice>[
                                        ...radarOnlinePeers,
                                        ...radarStandbyPeers,
                                      ];
                                      final connectedClients = widget.networkService.nonAppDevices
                                          .where((d) {
                                            if (widget.networkService.isSelfDevice(d) ||
                                                NetworkService.isRouterOrGatewayDevice(
                                                  d,
                                                  myLocalIp: myWideIp,
                                                  gatewayIp: gwWideIp,
                                                )) {
                                              return false;
                                            }
                                            final dMac = (d.mac ?? '').trim().toLowerCase();
                                            return !radarPeers.any((p) {
                                              if (p.ip.isNotEmpty && p.ip == d.ip) return true;
                                              final pMac = (p.mac ?? '').trim().toLowerCase();
                                              return dMac.isNotEmpty && pMac == dMac;
                                            });
                                          })
                                          .toList();
                                      final radarDevices = <PeerDevice>[
                                        ...radarPeers,
                                        ...connectedClients,
                                      ];
                                      return Column(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          Builder(
                                            builder: (radarCtx) => RadarPulseAnimation(
                                              size: 268,
                                              centerRadius: 24,
                                              showSweepBeam: true,
                                              devices: radarDevices,
                                              onDeviceTapWithRect: (d, nodeRect) {
                                                if (widget.networkService.isSelfDevice(d)) {
                                                  return;
                                                }
                                                final rect = nodeRect ?? anchorRectOf(radarCtx);
                                                if (d.hasApp) {
                                                  _showWideRadarPeerOptions(d, anchorRect: rect);
                                                } else {
                                                  _showNonAppDeviceInfo(d, anchorRect: rect);
                                                }
                                              },
                                            ),
                                          ),
                                          const SizedBox(height: 18),
                                          Text(
                                            'Tap Send Local Network',
                                            textAlign: TextAlign.center,
                                            style: TextStyle(fontSize: 22, fontWeight: FontWeight.w800, color: ink),
                                          ),
                                          const SizedBox(height: 8),
                                          Text(
                                            'Tap any popped-up device on the radar or select a peer on the left to chat, start an HD video call, or share files.',
                                            textAlign: TextAlign.center,
                                            style: TextStyle(fontSize: 13.5, color: inkMuted, height: 1.45),
                                          ),
                                        ],
                                      );
                                    },
                                  ),
                                ),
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

  void _confirmDeleteChat(PeerDevice peer, {Rect? anchorRect}) {
    final conv = _conversations[peer.id];
    final lastMsg = conv != null && conv.isNotEmpty ? conv.last : null;
    final lastPreview = lastMsg == null
        ? (peer.ip.isNotEmpty ? peer.ip.split(':').first : 'Direct P2P Chat')
        : (lastMsg.type == MessageType.file
            ? 'Attachment · ${lastMsg.fileName ?? 'File'}'
            : (lastMsg.type == MessageType.call
                ? '${lastMsg.callType == "video" ? "Video" : "Voice"} Call'
                : lastMsg.content));

    showLiquidGlassContextMenu<void>(
      context: context,
      anchorRect: anchorRect,
      accentColor: LiquidGlassTheme.systemRed,
      previewBuilder: buildLiquidGlassDevicePreview(
        icon: peer.platformIcon,
        name: peer.name,
        subtitle: lastPreview,
        badgeColor: LiquidGlassTheme.primary,
      ),
      title: peer.name,
      subtitle: 'Options for this conversation.',
      actions: [
        LiquidGlassContextAction(
          label: 'Rename Device',
          subtitle: 'Change nickname or device icon',
          icon: CupertinoIcons.pencil,
          onTap: () => _showRenameDialog(peer),
        ),
        LiquidGlassContextAction(
          label: 'Delete Chat Card',
          subtitle: 'Clear chat history from this device',
          icon: CupertinoIcons.trash_fill,
          isDestructive: true,
          onTap: () => _showDeleteConfirmationWindow(peer, anchorRect: anchorRect),
        ),
      ],
      cancelLabel: 'Cancel',
    );
  }

  void _showWideRadarPeerOptions(PeerDevice peer, {Rect? anchorRect}) {
    final wifiReachable = widget.networkService.isPeerReachableOnWifi(peer);
    final accent = peer.isWifiOnline
        ? LiquidGlassTheme.systemGreen
        : (peer.isBleOnline
            ? LiquidGlassTheme.systemCyan
            : LiquidGlassTheme.systemOrange);
    final subLabel = peer.isWifiOnline
        ? '${peer.ip}${peer.isBleOnline ? ' · Hybrid BLE' : ''}'
        : (wifiReachable
            ? '${peer.ip} · App closed (Wake Push)'
            : peer.transportLabel);
    final badgeLabel = peer.isOnline
        ? peer.transportLabel
        : (wifiReachable ? 'Standby' : 'Offline');
    showLiquidGlassContextMenu<void>(
      context: context,
      anchorRect: anchorRect,
      accentColor: accent,
      previewBuilder: buildLiquidGlassDevicePreview(
        icon: peer.platformIcon,
        name: peer.name,
        subtitle: subLabel,
        badgeColor: accent,
        badgeLabel: badgeLabel,
      ),
      title: peer.name,
      subtitle: peer.isWifiOnline
          ? 'Select a direct action on the local network.'
          : 'App closed on peer · messages and calls wake via push.',
      actions: [
        LiquidGlassContextAction(
          label: 'Open Chat',
          subtitle: 'Message & share files',
          icon: CupertinoIcons.chat_bubble_fill,
          onTap: () => _openChat(peer, true),
        ),
        if (peer.isWifiOnline || wifiReachable || peer.ip.isNotEmpty)
          LiquidGlassContextAction(
            label: 'Voice Call',
            subtitle: peer.isWifiOnline
                ? 'Direct P2P audio call'
                : 'Ring peer & wake via push',
            icon: CupertinoIcons.phone_fill,
            onTap: () => _startCall(peer),
          ),
        LiquidGlassContextAction(
          label: 'Rename Device',
          subtitle: 'Change nickname or device icon',
          icon: CupertinoIcons.pencil,
          onTap: () => _showRenameDialog(peer),
        ),
        if (peer.ip.isNotEmpty)
          LiquidGlassContextAction(
            label: 'Copy IP Address',
            subtitle: peer.ip,
            icon: CupertinoIcons.doc_on_doc,
            onTap: () {
              Clipboard.setData(ClipboardData(text: peer.ip));
              if (mounted) {
                LiquidGlassToastController.instance.showSuccess(
                  'Copied IP Address',
                  subtitle: peer.ip,
                );
              }
            },
          ),
      ],
      cancelLabel: 'Cancel',
    );
  }

  void _showDeleteConfirmationWindow(PeerDevice peer, {Rect? anchorRect}) {
    if (!mounted) return;
    showLiquidGlassContextMenu<void>(
      context: context,
      anchorRect: anchorRect,
      accentColor: LiquidGlassTheme.systemRed,
      title: 'Delete Chat with ${peer.name}?',
      subtitle: 'All messages & history for ${peer.name} will be permanently deleted and removed from Chats until you chat again.',
      actions: [
        LiquidGlassContextAction(
          label: 'OK',
          subtitle: 'Permanently delete chat & history',
          icon: CupertinoIcons.trash_fill,
          isDestructive: true,
          onTap: () => _executeDeleteChat(peer),
        ),
      ],
      cancelLabel: 'Cancel',
    );
  }

  Future<void> _executeDeleteChat(PeerDevice peer) async {
    await widget.storageService.hideChatPeer(peer.id);
    NotificationService().cancelPeerNotifications(peer.id);

    final removedKeys = <String>{peer.id};
    for (final entry in _conversations.entries) {
      if (entry.key == peer.id ||
          entry.value.any(
            (m) => m.senderId == peer.id || m.receiverId == peer.id,
          )) {
        removedKeys.add(entry.key);
      }
    }

    if (!mounted) return;
    setState(() {
      for (final key in removedKeys) {
        _conversations.remove(key);
        _loadedPeerIds.remove(key);
      }
      if (_selectedDesktopPeer != null &&
          (_selectedDesktopPeer!.id == peer.id || removedKeys.contains(_selectedDesktopPeer!.id))) {
        if (ActiveChatTracker.activePeerId == _selectedDesktopPeer!.id) {
          ActiveChatTracker.activePeerId = null;
        }
        _selectedDesktopPeer = null;
      }
    });
    if (ActiveChatTracker.activePeerId == peer.id) {
      ActiveChatTracker.activePeerId = null;
    }

    final purgedIds = await widget.storageService.clearAllChatsForPeer(
      peerId: peer.id,
      peerName: peer.name,
      peerIp: peer.ip,
    );

    if (mounted) {
      setState(() {
        for (final id in purgedIds) {
          _conversations.remove(id);
          _loadedPeerIds.remove(id);
        }
      });
      LiquidGlassToastController.instance.showSuccess(
        'Chat Deleted',
        subtitle: 'Removed ${peer.name} & erased all messages',
      );
    }
  }

  Widget _buildOfflineBanner() {
    final hybrid = widget.storageService.settings.isBluetoothHybridEnabled;
    final bannerColor = hybrid
        ? LiquidGlassTheme.semanticInk(context, LiquidGlassTheme.systemCyan)
        : LiquidGlassTheme.alertSurface(context);
    final glass = widget.storageService.settings.glassStrength;

    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 6),
      child: LiquidGlassSurface(
        borderRadius: 20,
        glassStrength: glass,
        liveBlur: false,
        accentWetColor: hybrid ? LiquidGlassTheme.systemCyan : LiquidGlassTheme.systemRed,
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
        child: Row(
          children: [
            Container(
              width: 34,
              height: 34,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: hybrid ? LiquidGlassTheme.systemCyan : LiquidGlassTheme.systemRed,
                shape: BoxShape.circle,
              ),
              child: Icon(
                hybrid ? CupertinoIcons.bluetooth : CupertinoIcons.wifi_slash,
                color: Colors.white,
                size: 16,
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    hybrid ? 'Wi-Fi Off · Bluetooth Mesh Active' : 'Offline · Wi-Fi Disconnected',
                    style: TextStyle(fontWeight: FontWeight.w800, fontSize: 13.5, color: bannerColor),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    hybrid
                        ? 'Nearby text chats keep relaying automatically over BLE Mesh.'
                        : 'Connect to Wi-Fi or turn on Hybrid Bluetooth Mesh in Settings.',
                    style: TextStyle(fontSize: 11.8, color: LiquidGlassTheme.inkMuted(context)),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _handleFileDrop(PeerDevice peer, File file, String name) async {
    if (!mounted) return;
    final int fileSize;
    try {
      final stat = await file.stat();
      if (stat.type != FileSystemEntityType.file) {
        if (mounted) {
          LiquidGlassToastController.instance.showError(
            'Cannot Send Item',
            subtitle: 'Only regular files can be sent',
          );
        }
        return;
      }
      fileSize = stat.size;
    } catch (e) {
      if (mounted) {
        LiquidGlassToastController.instance.showError(
          'File Unavailable',
          subtitle: '$e',
        );
      }
      return;
    }
    if (!mounted) return;
    await widget.storageService.unhideChatPeer(peer.id);
    final messageId = const Uuid().v4();

    final fileMsg = ChatMessage(
      id: messageId,
      senderId: widget.storageService.settings.deviceId,
      senderName: widget.storageService.settings.deviceName,
      receiverId: peer.id,
      type: MessageType.file,
      content: name,
      fileName: name,
      fileSize: fileSize,
      filePath: file.path,
      timestamp: DateTime.now(),
      isMe: true,
      status: MessageStatus.sending,
      transferProgress: 0.01,
      isRead: true,
    );
    await widget.storageService.updateMessages(peer.id, (existing) {
      if (existing.any((m) => m.id == messageId)) return false;
      existing.add(fileMsg);
      return true;
    });

    ActiveTransferTracker.updateProgress(
      messageId: messageId,
      peerId: peer.id,
      fileName: name,
      fileSize: fileSize,
      isUpload: true,
      progress: 0.01,
      speed: '',
    );

    NotificationService().showFileTransferProgressNotification(
      messageId: messageId,
      title: 'Sending file to ${peer.name}',
      fileName: name,
      progress: 0.01,
      speedStr: '',
      isUpload: true,
    );

    LiquidGlassToastController.instance.showInfo(
      'Sending $name',
      subtitle: 'Transferring to ${peer.name}',
    );

    try {
      final sent = await widget.transferService.sendFile(
        peer: peer,
        file: file,
        originalFileName: name,
        messageId: messageId,
        onProgress: (progress, speedStr, timeRemaining) {
          ActiveTransferTracker.updateProgress(
            messageId: messageId,
            peerId: peer.id,
            fileName: name,
            fileSize: fileSize,
            filePath: file.path,
            isUpload: true,
            progress: progress,
            speed: speedStr,
            timeRemaining: timeRemaining,
          );
          NotificationService().showFileTransferProgressNotification(
            messageId: messageId,
            title: 'Sending file to ${peer.name}',
            fileName: name,
            progress: progress,
            speedStr: speedStr,
            timeRemaining: timeRemaining,
            isUpload: true,
          );
        },
      );
      await NotificationService().cancelFileTransferNotification(messageId);
      await widget.storageService.updateMessages(peer.id, (updated) {
        final idx = updated.indexWhere((m) => m.id == messageId);
        if (idx != -1) {
          updated[idx] = sent;
        } else {
          updated.add(sent);
        }
        return true;
      });

      if (sent.status == MessageStatus.delivered) {
        ActiveTransferTracker.markCompleted(messageId);
        if (mounted) {
          LiquidGlassToastController.instance.showSuccess(
            'Sent to ${peer.name}',
            subtitle: name,
          );
        }
      } else if (sent.status == MessageStatus.cancelled) {
        ActiveTransferTracker.markCancelled(messageId, reason: sent.cancelReason ?? 'Cancelled');
        if (mounted) {
          LiquidGlassToastController.instance.showInfo(
            'Transfer Cancelled',
            subtitle: sent.cancelReason ?? name,
          );
        }
      } else {
        ActiveTransferTracker.markFailed(messageId, reason: sent.cancelReason ?? 'Failed');
        if (mounted) {
          LiquidGlassToastController.instance.showError(
            'Failed to Send $name',
            subtitle: sent.cancelReason ?? 'Transfer interrupted',
          );
        }
      }
    } catch (e) {
      ActiveTransferTracker.markFailed(messageId, reason: 'Failed');
      await NotificationService().cancelFileTransferNotification(messageId);
      await widget.storageService.updateMessages(peer.id, (updated) {
        final idx = updated.indexWhere((m) => m.id == messageId);
        if (idx == -1) return false;
        updated[idx].status = MessageStatus.failed;
        updated[idx].cancelReason = '$e';
        updated[idx].transferStoppedAt = DateTime.now();
        return true;
      });
      if (mounted) {
        LiquidGlassToastController.instance.showError(
          'Failed to Send $name',
          subtitle: '$e',
        );
      }
    }
  }

  static final RegExp _nonAlnumRx = RegExp(r'[^a-z0-9]');

  String _normalizeDeviceName(String name) {
    return name
        .toLowerCase()
        .replaceAll("'s", "")
        .replaceAll("’s", "")
        .replaceAll(_nonAlnumRx, '')
        .trim();
  }

  Widget _buildChatsTab(List<PeerDevice> peers, String myIp, bool isWideScreen) {
    final nonAppDevices = widget.networkService.nonAppDevices;
    final isConnected = widget.networkService.isWifiConnected;
    final myNormName = _normalizeDeviceName(widget.networkService.settings.deviceName);

    // Display all known Tap Send peers (both online and offline with chats)
    final displayPeers = <PeerDevice>[];
    final seenIds = <String>{};
    final seenIps = <String>{};
    final seenNormNames = <String>{};

    for (final peer in peers) {
      if (peer.id == widget.networkService.settings.deviceId) continue;
      if (widget.storageService.isChatHidden(peer.id)) continue;
      if (widget.networkService.myLocalIp != null && peer.ip == widget.networkService.myLocalIp) continue;
      if (peer.ip == '127.0.0.1' || peer.ip == '::1') continue;
      final normName = _normalizeDeviceName(peer.name);
      if (normName.isNotEmpty && normName == myNormName &&
          (peer.ip == widget.networkService.myLocalIp || peer.ip == '127.0.0.1' || peer.ip.isEmpty)) {
        continue;
      }
      if (normName == 'device' || normName == 'peerdevice' || normName == 'nearbydevice') continue;
      if (seenIds.contains(peer.id)) continue;
      if (peer.ip.isNotEmpty && seenIps.contains(peer.ip)) continue;
      seenIds.add(peer.id);
      if (peer.ip.isNotEmpty) seenIps.add(peer.ip);
      if (normName.isNotEmpty) seenNormNames.add(normName);
      displayPeers.add(peer);
    }

    // Build a map of known peers from storageService
    final knownPeersList = widget.storageService.getKnownPeersSync();
    final knownPeersMap = {for (final p in knownPeersList) p.id: p};

    // Also include any peers with existing legitimate conversations that haven't been seen yet
    for (final peerId in _conversations.keys.toList()) {
      if (peerId == widget.networkService.settings.deviceId) continue;
      if (widget.storageService.isChatHidden(peerId)) continue;
      if (seenIds.contains(peerId)) continue;

      final conv = _conversations[peerId];
      if (conv == null || conv.isEmpty) continue;

      // Extract genuine peer name from messages (preferring messages sent by the peer)
      String? peerName;
      for (final m in conv) {
        if (!m.isMe && m.senderName.trim().isNotEmpty) {
          final cand = m.senderName.trim();
          final normCand = _normalizeDeviceName(cand);
          if (normCand != 'device' && normCand != 'peerdevice' && normCand != 'peer' && normCand != 'nearbydevice') {
            peerName = cand;
            break;
          }
        }
      }

      // If not found in incoming messages, check known peers in storage
      final known = knownPeersMap[peerId];
      if (peerName == null) {
        if (known != null && known.name.trim().isNotEmpty) {
          final normCand = _normalizeDeviceName(known.name.trim());
          if (normCand != 'device' && normCand != 'peerdevice' && normCand != 'peer' && normCand != 'nearbydevice') {
            peerName = known.name.trim();
          }
        }
      }

      // Never permanently delete chats during build() — fallback cleanly for outbound-only/unknown peers.
      if (peerName == null || peerName.trim().isEmpty) {
        peerName = 'Tap Send Peer';
      }

      final normPeerName = _normalizeDeviceName(peerName);
      if (known?.ip != null && known!.ip.isNotEmpty && seenIps.contains(known.ip)) {
        continue;
      }

      // Legitimate offline peer with saved chat
      final customName = widget.storageService.getCustomPeerName(peerId);
      final customIcon = widget.storageService.getCustomPeerIcon(peerId);
      final placeholder = PeerDevice(
        id: peerId,
        name: (customName != null && customName.isNotEmpty) ? customName : peerName,
        ip: known?.ip ?? '',
        port: known?.port ?? 0,
        platform: known?.platform ?? 'unknown',
        lastSeen: DateTime.fromMillisecondsSinceEpoch(0),
        hasApp: known?.hasApp ?? true,
        customIcon: customIcon ?? known?.customIcon,
      );

      seenIds.add(peerId);
      if (known?.ip != null && known!.ip.isNotEmpty) seenIps.add(known.ip);
      if (normPeerName.isNotEmpty) seenNormNames.add(normPeerName);
      displayPeers.add(placeholder);
    }

    // Deterministic & Rock-Solid Sort: Reachable peers first, then latest message timestamp, then name!
    displayPeers.sort((a, b) {
      final aReach = widget.networkService.isPeerReachableNow(a);
      final bReach = widget.networkService.isPeerReachableNow(b);
      if (aReach && !bReach) return -1;
      if (!aReach && bReach) return 1;
      final convA = _conversations[a.id];
      final convB = _conversations[b.id];
      final hasMsgsA = convA != null && convA.isNotEmpty;
      final hasMsgsB = convB != null && convB.isNotEmpty;
      if (hasMsgsA && hasMsgsB) {
        return convB.last.timestamp.compareTo(convA.last.timestamp);
      }
      if (hasMsgsA && !hasMsgsB) return -1;
      if (!hasMsgsA && hasMsgsB) return 1;
      return a.name.toLowerCase().compareTo(b.name.toLowerCase());
    });

    // Devices without Tap Send: exclude broadcast addresses, self, router/gateway, and any device that has the app
    final filteredNonAppDevices = nonAppDevices.where((dev) =>
        !dev.ip.endsWith('.255') &&
        !dev.ip.endsWith('.0') &&
        dev.ip != '255.255.255.255' &&
        !widget.networkService.isSelfDevice(dev) &&
        !NetworkService.isRouterOrGatewayDevice(
          dev,
          myLocalIp: widget.networkService.myLocalIp,
          gatewayIp: widget.networkService.gatewayIp,
        ) &&
        !peers.any((p) =>
            p.ip == dev.ip ||
            (dev.mac != null &&
                dev.mac!.isNotEmpty &&
                p.mac != null &&
                p.mac!.toLowerCase() == dev.mac!.toLowerCase())) &&
        !displayPeers.any((p) =>
            p.ip == dev.ip ||
            (dev.mac != null &&
                dev.mac!.isNotEmpty &&
                p.mac != null &&
                p.mac!.toLowerCase() == dev.mac!.toLowerCase()))
    ).toList();

    Widget buildMobileQuickPills() {
      final quickSettings = widget.storageService.settings;
      final quickMuted = LiquidGlassTheme.inkMuted(context);
      final quickAccent = LiquidGlassTheme.accentInk(context);
      final quickPad = ResponsiveLayout.horizontalPadding(context);
      return Padding(
        padding: EdgeInsets.fromLTRB(quickPad, 4, quickPad, 4),
        child: SizedBox(
          height: 30,
          child: ListView(
            scrollDirection: Axis.horizontal,
            children: [
              _buildModePill(
                label: quickSettings.autoAcceptFiles ? 'Auto-Accept' : 'Ask Accept',
                icon: quickSettings.autoAcceptFiles
                    ? CupertinoIcons.arrow_down_circle_fill
                    : CupertinoIcons.arrow_down_circle,
                color: quickSettings.autoAcceptFiles
                    ? LiquidGlassTheme.systemGreen
                    : quickMuted,
                active: quickSettings.autoAcceptFiles,
                onTap: () {
                  quickSettings.autoAcceptFiles = !quickSettings.autoAcceptFiles;
                  widget.storageService.saveSettings();
                  setState(() {});
                },
              ),
              const SizedBox(width: 6),
              _buildModePill(
                label: quickSettings.autoAnswerCalls ? 'Auto-Answer' : 'Ring Calls',
                icon: quickSettings.autoAnswerCalls
                    ? CupertinoIcons.phone_fill_arrow_down_left
                    : CupertinoIcons.phone_down,
                color: quickSettings.autoAnswerCalls
                    ? LiquidGlassTheme.systemBlue
                    : quickMuted,
                active: quickSettings.autoAnswerCalls,
                onTap: () {
                  quickSettings.autoAnswerCalls = !quickSettings.autoAnswerCalls;
                  widget.storageService.saveSettings();
                  setState(() {});
                },
              ),
              const SizedBox(width: 6),
              _buildModePill(
                label: quickSettings.transportMode == 'hybrid'
                    ? 'Hybrid BLE'
                    : (quickSettings.transportMode == 'bluetooth' ? 'BLE Only' : 'Wi-Fi'),
                icon: quickSettings.transportMode == 'bluetooth'
                    ? CupertinoIcons.bluetooth
                    : (quickSettings.transportMode == 'hybrid'
                        ? CupertinoIcons.arrow_branch
                        : CupertinoIcons.wifi),
                color: quickSettings.isBluetoothHybridEnabled
                    ? LiquidGlassTheme.systemCyan
                    : quickAccent,
                active: quickSettings.isBluetoothHybridEnabled,
                onTap: () => setState(() => _mobileTabIndex = 2),
              ),
            ],
          ),
        ),
      );
    }

    if (displayPeers.isEmpty && filteredNonAppDevices.isEmpty) {
      return ListView(
        physics: _platformScrollPhysics,
        padding: EdgeInsets.only(bottom: isWideScreen ? 20 : 112),
        children: [
          if (!isWideScreen) buildMobileQuickPills(),
          if (!isConnected) _buildOfflineBanner(),
          Center(
            child: Padding(
              padding: const EdgeInsets.all(22.0),
              child: LiquidGlassSurface(
                borderRadius: 26,
                glassStrength: widget.storageService.settings.glassStrength,
                liveBlur: false,
                padding: const EdgeInsets.all(24),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const RadarPulseAnimation(size: 136, centerRadius: 18),
                    const SizedBox(height: 18),
                    Text(
                      isConnected
                          ? 'Scanning for nearby devices...'
                          : (widget.storageService.settings.isBluetoothHybridEnabled
                              ? 'Bluetooth Mesh Standby'
                              : 'You are Offline'),
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: 17,
                        fontWeight: FontWeight.w800,
                        color: LiquidGlassTheme.ink(context),
                      ),
                    ),
                    const SizedBox(height: 8),
                    Text(
                      isConnected
                          ? 'Open Tap Send on another device connected to this Wi-Fi or within Bluetooth range.\nLocal IP: $myIp'
                          : 'Waiting for nearby Bluetooth Mesh devices or Wi-Fi connection.',
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: 13,
                        color: LiquidGlassTheme.inkMuted(context),
                        height: 1.42,
                      ),
                    ),
                    if (!isWideScreen) ...[
                      const SizedBox(height: 18),
                      LiquidGlassProminentButton(
                        onTap: _triggerRefreshAnimation,
                        height: 44,
                        borderRadius: 22,
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            RotationTransition(
                              turns: _rotateController,
                              child: const Icon(CupertinoIcons.arrow_clockwise, size: 16, color: LiquidGlassTheme.mintMist),
                            ),
                            const SizedBox(width: 8),
                            Text(
                              isConnected ? 'Scan Now' : 'Scan Again',
                              style: const TextStyle(color: LiquidGlassTheme.mintMist, fontWeight: FontWeight.w800, fontSize: 13.5),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ],
      );
    }

    return CustomScrollView(
      physics: _platformScrollPhysics,
      slivers: [
        if (!isWideScreen)
          SliverToBoxAdapter(child: buildMobileQuickPills()),
        if (!isConnected)
          SliverToBoxAdapter(child: _buildOfflineBanner()),

        // 1. Tap Send Peers (All peers & active chats)
        SliverPadding(
          padding: const EdgeInsets.symmetric(vertical: 8),
          sliver: SliverList.builder(
            itemCount: displayPeers.length,
            addRepaintBoundaries: true,
            itemBuilder: (context, index) {
              final peer = displayPeers[index];
              final conv = _conversations[peer.id];
              final lastMsg = conv != null && conv.isNotEmpty ? conv.last : null;
              final unreadCount = conv?.where((m) => !m.isMe && !m.isRead).length ?? 0;
              final wifiReachable = widget.networkService.isPeerReachableOnWifi(peer);

              return Builder(
                builder: (tileCtx) => DeviceTile(
                  key: ValueKey(peer.id),
                  peer: peer,
                  isSelected: isWideScreen && _selectedDesktopPeer?.id == peer.id,
                  isWifiReachable: wifiReachable,
                  unreadCount: unreadCount,
                  lastMessageText: lastMsg != null
                      ? (lastMsg.type == MessageType.file
                          ? lastMsg.fileName
                          : (lastMsg.type == MessageType.call
                              ? '${lastMsg.callType == "video" ? "Video" : "Voice"} Call'
                              : lastMsg.content))
                      : (peer.isOnline
                          ? 'Tap to chat or send'
                          : (wifiReachable ? 'On Wi-Fi · App closed' : 'Offline · Tap to view')),
                  lastMessageTime: lastMsg != null
                      ? _timeFmt.format(lastMsg.timestamp)
                      : null,
                  isFile: lastMsg?.type == MessageType.file,
                  onChat: () => _openChat(peer, isWideScreen),
                  onCall: () => _startCall(peer),
                  onLongPress: () => _confirmDeleteChat(
                    peer,
                    anchorRect: anchorRectOf(tileCtx),
                  ),
                  onFileDropped: (file, name) => _handleFileDrop(peer, file, name),
                ),
              );
            },
          ),
        ),

        // 2. Subnet Devices without Tap Send installed
        if (filteredNonAppDevices.isNotEmpty) ...[
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
              child: Row(
                children: [
                  Icon(CupertinoIcons.device_laptop, size: 15, color: ClayTheme.mutedTextColor(context)),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      'Other Devices on Wi-Fi (${filteredNonAppDevices.length})',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w800,
                        color: ClayTheme.mutedTextColor(context),
                        letterSpacing: 0.2,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
          SliverList.builder(
            itemCount: filteredNonAppDevices.length,
            addRepaintBoundaries: true,
            itemBuilder: (context, index) {
              final dev = filteredNonAppDevices[index];
              return Builder(
                builder: (tileCtx) => DeviceTile(
                  key: ValueKey(dev.id),
                  peer: dev,
                  onChat: () => _showNonAppDeviceInfo(
                    dev,
                    anchorRect: anchorRectOf(tileCtx),
                  ),
                  onCall: () => _showNonAppDeviceInfo(
                    dev,
                    anchorRect: anchorRectOf(tileCtx),
                  ),
                  onLongPress: () => _showNonAppDeviceInfo(
                    dev,
                    anchorRect: anchorRectOf(tileCtx),
                  ),
                  lastMessageText: 'Connected to Wi-Fi · App not running',
                ),
              );
            },
          ),
        ],
        SliverToBoxAdapter(child: SizedBox(height: isWideScreen ? 16 : 112)),
      ],
    );
  }
}

class _LiquidGlassTabStage extends StatefulWidget {
  const _LiquidGlassTabStage({
    required this.index,
    required this.children,
    required this.transitioningNotifier,
  });

  final int index;
  final List<Widget> children;
  final ValueNotifier<bool> transitioningNotifier;

  @override
  State<_LiquidGlassTabStage> createState() => _LiquidGlassTabStageState();
}

class _LiquidGlassTabStageState extends State<_LiquidGlassTabStage>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl;
  double _dir = 1.0;

  @override
  void initState() {
    super.initState();
    _ctrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 210),
      value: 1.0,
    );
    _ctrl.addStatusListener((status) {
      if (status == AnimationStatus.completed || status == AnimationStatus.dismissed) {
        if (widget.transitioningNotifier.value) {
          widget.transitioningNotifier.value = false;
          WidgetsBinding.instance.ensureVisualUpdate();
        }
      }
    });
  }

  @override
  void didUpdateWidget(_LiquidGlassTabStage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.index != widget.index) {
      _dir = widget.index > oldWidget.index ? 1.0 : -1.0;
      widget.transitioningNotifier.value = true;
      _ctrl.forward(from: 0.0);
    }
  }

  @override
  void dispose() {
    if (widget.transitioningNotifier.value) {
      widget.transitioningNotifier.value = false;
    }
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final stack = IndexedStack(
      index: widget.index,
      children: widget.children,
    );

    return AnimatedBuilder(
      animation: _ctrl,
      child: stack,
      builder: (context, child) {
        final raw = _ctrl.value;
        if (raw >= 0.999) return child ?? const SizedBox.shrink();
        final p = const Cubic(0.22, 1.0, 0.36, 1.0).transform(raw);
        // Pure GPU transform (no offscreen Opacity saveLayer!) eliminates tab lag & completion flash
        return ClipRect(
          child: FractionalTranslation(
            translation: Offset(0.045 * _dir * (1.0 - p), 0.0),
            child: Transform.scale(
              scale: 0.985 + 0.015 * p,
              child: child,
            ),
          ),
        );
      },
    );
  }
}
