import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' show PlatformDispatcher;
import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:permission_handler/permission_handler.dart';
import 'models/chat_message.dart';
import 'models/peer_device.dart';
import 'services/call_service.dart';
import 'services/hybrid_ble_service.dart';
import 'services/local_server.dart';
import 'services/native_audio_service.dart';
import 'services/network_service.dart';
import 'services/notification_service.dart';
import 'services/security_service.dart';
import 'services/storage_service.dart';
import 'services/transfer_service.dart';
import 'services/active_chat_tracker.dart';
import 'services/active_transfer_tracker.dart';
import 'theme/clay_theme.dart';
import 'theme/glass_scene.dart';
import 'theme/liquid_glass_surface.dart';
import 'theme/liquid_glass_theme.dart';
import 'ui/screens/call_screen.dart';
import 'ui/screens/home_screen.dart';
import 'ui/screens/lock_screen.dart';
import 'ui/widgets/floating_call_overlay.dart';
import 'ui/widgets/file_request_dialog.dart';
import 'ui/widgets/liquid_glass_push_overlay.dart';
import 'ui/widgets/liquid_glass_toast_overlay.dart';

final GlobalKey<NavigatorState> rootNavigatorKey = GlobalKey<NavigatorState>();

void main() async {
  WidgetsFlutterBinding.ensureInitialized();

  // Unlock maximum display refresh rate (144Hz / 120Hz) for ultra-fluid 144 FPS UI
  NativeAudioService.enableMaxRefreshRate();
  NativeAudioService.initialize();

  // Production-grade error handling (prevents unhandled async exceptions from crashing the UI isolate)
  FlutterError.onError = (FlutterErrorDetails details) {
    FlutterError.presentError(details);
    debugPrint('FLUTTER_ERROR: ${details.exceptionAsString()}\n${details.stack}');
  };
  PlatformDispatcher.instance.onError = (Object error, StackTrace stack) {
    debugPrint('UNHANDLED_ASYNC_ERROR: $error\n$stack');
    return true;
  };

  // Set system UI overlay style
  SystemChrome.setSystemUIOverlayStyle(
    const SystemUiOverlayStyle(
      statusBarColor: Colors.transparent,
      statusBarIconBrightness: Brightness.dark,
      systemNavigationBarColor: ClayTheme.background,
      systemNavigationBarIconBrightness: Brightness.dark,
    ),
  );

  // 1. Initialize persistent storage & GLSL Liquid Glass shader
  final storageService = StorageService();
  await storageService.init();
  ClayTheme.activeAccentKey = storageService.settings.accentColorKey;
  LiquidGlassTheme.activeAccentKey = storageService.settings.accentColorKey;
  await LiquidGlassShaderHost.ensureLoaded();

  // 2. Initialize native notification & security services
  final notificationService = NotificationService();
  final securityService = SecurityService(storageService: storageService);

  // 4. Network, Hybrid BLE Mesh & transfer services
  final networkService = NetworkService(
    settings: storageService.settings,
    storageService: storageService,
  );
  final bleService = HybridBleService(settings: storageService.settings);
  final transferService = TransferService(
    settings: storageService.settings,
    bleService: bleService,
    isLocalWifiConnected: () => networkService.isWifiConnected,
    livePeerLookup: networkService.findPeerById,
  );
  final callService = CallService(
    settings: storageService.settings,
    transferService: transferService,
  );

  // 5. Streams for incoming messages, files, read receipts, and deletions
  final incomingMessageStream = StreamController<ChatMessage>.broadcast();
  final incomingFileStream = StreamController<ChatMessage>.broadcast();
  final incomingReceiptStream = StreamController<dynamic>.broadcast();
  final incomingDeleteStream = StreamController<Map<String, String>>.broadcast();
  final incomingFileProgressStream = StreamController<Map<String, dynamic>>.broadcast();
  final incomingFileCancelStream = StreamController<dynamic>.broadcast();
  final incomingTypingStream = StreamController<Map<String, dynamic>>.broadcast();
  final notificationOpenChatStream = StreamController<String>.broadcast();
  Future<bool> isAppInForegroundAsync() =>
      notificationService.isDesktopWindowFocused();

  // Instant offline detection on connection failure
  transferService.onPeerUnreachable = (peerId) {
    networkService.markPeerOffline(peerId);
  };

  transferService.onUploadProgress = (messageId, peerId, fileName, progress, speedStr, timeRemaining) {
    ActiveTransferTracker.updateProgress(
      messageId: messageId,
      peerId: peerId,
      fileName: fileName,
      isUpload: true,
      progress: progress,
      speed: speedStr,
      timeRemaining: timeRemaining,
    );
    if (progress >= 1.0) {
      ActiveTransferTracker.markCompleted(messageId);
      notificationService.cancelFileTransferNotification(messageId);
    } else {
      final peerName = networkService.findPeerById(peerId)?.name ?? 'Peer';
      notificationService.showFileTransferProgressNotification(
        messageId: messageId,
        title: 'Sending file to $peerName',
        fileName: fileName,
        progress: progress,
        speedStr: speedStr,
        timeRemaining: timeRemaining,
        isUpload: true,
      );
    }
    incomingFileProgressStream.add({
      'messageId': messageId,
      'progress': progress,
      'speed': speedStr,
      'timeRemaining': timeRemaining,
      'isUpload': true,
    });
  };

  NativeAudioService.onWifiStateChanged = (connected) {
    networkService.handleWifiStateChanged(connected);
  };

  networkService.onWifiDisconnected = () {
    // Keep user on active screen (chats & BLE hybrid mode remain usable offline);
    // UI reactively updates status banners without popping open modals or calls.
  };

  // Auto-deliver any pending/offline text messages when a peer comes online
  final deliveringPeerIds = <String>{};
  Future<void> flushOutboxForPeer(PeerDevice peer) async {
    if (deliveringPeerIds.contains(peer.id)) return;
    deliveringPeerIds.add(peer.id);
    try {
      final messages = await storageService.loadMessages(peer.id);
      final pending = messages
          .where((m) =>
              m.isMe &&
              m.type == MessageType.text &&
              (m.status == MessageStatus.sending ||
                  m.status == MessageStatus.failed))
          .toList();
      if (pending.isEmpty) return;

      final deliveredIds = <String>{};
      for (final m in pending) {
        final sent = await transferService.sendTextMessage(
          peer: peer,
          content: m.content,
          messageId: m.id,
        );
        if (sent.status == MessageStatus.delivered) {
          deliveredIds.add(m.id);
        } else if (sent.status == MessageStatus.sent) {
          // BLE queued only: wait for onBleDeliveryAckFromPeer before upgrading to delivered.
          continue;
        } else {
          break;
        }
      }
      if (deliveredIds.isNotEmpty) {
        await storageService.updateMessages(peer.id, (current) {
          bool changed = false;
          for (final msg in current) {
            if (deliveredIds.contains(msg.id) &&
                msg.status != MessageStatus.read) {
              msg.status = MessageStatus.delivered;
              changed = true;
            }
          }
          return changed;
        });
      }
    } catch (_) {
    } finally {
      deliveringPeerIds.remove(peer.id);
    }
  }

  networkService.onPeerCameOnline = flushOutboxForPeer;

  // 6. Local P2P Server (handles instant auto-accept uploads, chat, read receipts & calls)
  final localServer = LocalServer(settings: storageService.settings);
  transferService.localServer = localServer;
  transferService.localIpProvider = () => networkService.myLocalIp;
  transferService.onPairTokenReceived = (_, _) {
    unawaited(storageService.saveSettings());
  };
  localServer.onPeerTrusted = (_, _) {
    unawaited(storageService.saveSettings());
  };

  localServer.onPendingMessagesAcked = (peerId, messageIds) {
    if (messageIds.isEmpty) return;
    incomingReceiptStream.add({
      'readerId': peerId,
      'messageIds': messageIds,
      'isDeliveryAck': true,
    });
    final idSet = messageIds.toSet();
    unawaited(storageService.updateMessages(peerId, (existing) {
      bool changed = false;
      for (final msg in existing) {
        if (msg.isMe &&
            idSet.contains(msg.id) &&
            (msg.status == MessageStatus.sending ||
                msg.status == MessageStatus.failed)) {
          msg.status = MessageStatus.delivered;
          changed = true;
        }
      }
      return changed;
    }));
  };

  localServer.isTrustedCaller = (callerId) {
    if (callerId.isEmpty) return false;
    final known = storageService.getKnownPeersSync();
    final hasChat = storageService.getChatPeerIds().contains(callerId);
    return hasChat || known.any((p) => p.id == callerId);
  };
  localServer.activeCallPeerIp = () => callService.activePeer?.ip;

  localServer.onMessageReceived = (msg) {
    storageService.unhideChatPeer(msg.senderId);
    incomingMessageStream.add(msg);
    unawaited(storageService.updateMessages(msg.senderId, (existing) {
      if (existing.any((m) => m.id == msg.id)) return false;
      existing.add(msg);
      return true;
    }));

    // Native OS (background/unfocused) or Floating Liquid Glass Push Banner (focused).
    // Check real foreground focus FIRST so Windows tray/unfocused split-pane never suppresses alerts.
    unawaited(() async {
      final fg = await isAppInForegroundAsync();
      if (fg && ActiveChatTracker.isChatOpenWith(msg.senderId, assumeForeground: true)) return;
      await notificationService.showMessageNotification(
        messageId: msg.id,
        senderName: msg.senderName,
        content: msg.content,
        senderId: msg.senderId,
        transport: msg.transport,
        showInAppBanner: fg,
        showSystemNotification: !fg,
      );
    }());
  };

  final Map<String, ChatMessage> activeIncomingFiles = {};
  final Map<String, FileTransferRequest> pendingFileRequests = {};

  notificationService.onNotificationQuickReply = (peerId, replyText) async {
    final trimmed = replyText.trim();
    if (trimmed.isEmpty) return;
    storageService.unhideChatPeer(peerId);
    final peer = networkService.findPeerById(peerId);
    final ChatMessage sent;
    if (peer == null) {
      sent = ChatMessage(
        id: DateTime.now().microsecondsSinceEpoch.toString(),
        senderId: storageService.settings.deviceId,
        senderName: storageService.settings.deviceName,
        receiverId: peerId,
        type: MessageType.text,
        content: trimmed,
        timestamp: DateTime.now(),
        isMe: true,
        status: MessageStatus.sending,
      );
    } else {
      sent = await transferService.sendTextMessage(
        peer: peer,
        content: trimmed,
      );
    }
    await storageService.updateMessages(peerId, (existing) {
      existing.add(sent);
      return true;
    });
    incomingMessageStream.add(sent);
  };

  notificationService.onNotificationMarkRead = (peerId) async {
    final unreadIds = await storageService.updateMessagesWithResult<List<String>>(
      peerId,
      (existing) {
        final ids = existing
            .where((m) => !m.isMe && !m.isRead)
            .map((m) => m.id)
            .toList();
        if (ids.isEmpty) return (false, const <String>[]);
        for (final m in existing) {
          if (!m.isMe) m.isRead = true;
        }
        return (true, ids);
      },
    );
    if (unreadIds.isEmpty) return;
    final peer = networkService.findPeerById(peerId);
    if (peer != null) {
      await transferService.sendReadReceipt(peer: peer, messageIds: unreadIds);
    }
  };

  final Map<String, Route<dynamic>> activeFileRequestRoutes = {};
  void dismissFileRequestDialog(String messageId) {
    final route = activeFileRequestRoutes.remove(messageId);
    if (route != null && route.isActive) {
      rootNavigatorKey.currentState?.removeRoute(route);
    }
  }

  notificationService.onNotificationFileDecision = (messageId, accepted) {
    final req = pendingFileRequests.remove(messageId);
    LiquidGlassPushController.instance.dismiss('req_$messageId');
    dismissFileRequestDialog(messageId);
    notificationService.cancelFileRequestNotification(messageId);
    if (req == null) return;
    if (accepted) {
      req.accept();
    } else {
      req.decline();
    }
  };

  notificationService.onNotificationCallAction = (accepted) {
    if (accepted) {
      callService.answerCall();
    } else {
      callService.rejectCall();
    }
  };

  void presentFileRequestUi(FileTransferRequest request) {
    if (!pendingFileRequests.containsKey(request.messageId)) return;
    if (!activeFileRequestRoutes.containsKey(request.messageId)) {
      LiquidGlassPushController.instance.show(
        InAppPushNotice(
          id: 'req_${request.messageId}',
          kind: PushNoticeKind.fileRequest,
          peerId: request.senderId,
          title: 'File Request from ${request.senderName}',
          subtitle: '${request.fileName} · ${ChatMessage.formatBytes(request.fileSize)}',
          body: 'Direct P2P over LAN · Accept to save into Downloads/Tap Send',
          transportLabel: 'Wi-Fi',
          accentColor: LiquidGlassTheme.systemOrange,
          duration: const Duration(seconds: 15),
          primaryActionLabel: 'Accept',
          secondaryActionLabel: 'Decline',
          onPrimaryAction: () {
            pendingFileRequests.remove(request.messageId);
            notificationService.cancelFileRequestNotification(request.messageId);
            dismissFileRequestDialog(request.messageId);
            request.accept();
          },
          onSecondaryAction: () {
            pendingFileRequests.remove(request.messageId);
            notificationService.cancelFileRequestNotification(request.messageId);
            dismissFileRequestDialog(request.messageId);
            request.decline();
          },
        ),
      );
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!pendingFileRequests.containsKey(request.messageId)) return;
        if (activeFileRequestRoutes.containsKey(request.messageId)) return;
        final navState = rootNavigatorKey.currentState;
        final overlayContext = navState?.overlay?.context ?? navState?.context;
        if (overlayContext != null && navState != null && navState.mounted) {
          late final DialogRoute<void> dialogRoute;
          dialogRoute = DialogRoute<void>(
            context: overlayContext,
            barrierDismissible: false,
            builder: (dialogCtx) => FileRequestDialog(
              request: request,
              onAccepted: () {
                pendingFileRequests.remove(request.messageId);
                activeFileRequestRoutes.remove(request.messageId);
                LiquidGlassPushController.instance.dismiss('req_${request.messageId}');
                if (dialogRoute.isActive) {
                  navState.removeRoute(dialogRoute);
                }
                notificationService.cancelFileRequestNotification(request.messageId);
                request.accept();
              },
              onAcceptAndTrust: request.senderId.isNotEmpty && request.senderId != 'unknown'
                  ? () {
                      pendingFileRequests.remove(request.messageId);
                      activeFileRequestRoutes.remove(request.messageId);
                      LiquidGlassPushController.instance.dismiss('req_${request.messageId}');
                      if (dialogRoute.isActive) {
                        navState.removeRoute(dialogRoute);
                      }
                      notificationService.cancelFileRequestNotification(request.messageId);
                      request.acceptAndTrust();
                    }
                  : null,
              onDeclined: () {
                pendingFileRequests.remove(request.messageId);
                activeFileRequestRoutes.remove(request.messageId);
                LiquidGlassPushController.instance.dismiss('req_${request.messageId}');
                if (dialogRoute.isActive) {
                  navState.removeRoute(dialogRoute);
                }
                notificationService.cancelFileRequestNotification(request.messageId);
                request.decline();
              },
            ),
          );
          activeFileRequestRoutes[request.messageId] = dialogRoute;
          navState.push(dialogRoute).whenComplete(() {
            activeFileRequestRoutes.remove(request.messageId);
          });
        }
      });
    }
  }

  localServer.onFileRequestReceived = (request) {
    storageService.unhideChatPeer(request.senderId);
    pendingFileRequests[request.messageId] = request;
    unawaited(() async {
      final fg = await isAppInForegroundAsync();
      final winVisible = Platform.isWindows
          ? await notificationService.isDesktopWindowVisible()
          : fg;
      if (!fg) {
        await notificationService.showFileRequestNotification(
          messageId: request.messageId,
          senderName: request.senderName,
          fileName: request.fileName,
          fileSize: request.fileSize,
        );
      }

      // On Windows desktop, show the in-app banner & approval dialog whenever
      // the Tap Send window is visible on screen (even if unfocused behind another
      // window) so incoming file requests never appear silently dropped.
      if (fg || (Platform.isWindows && winVisible)) {
        presentFileRequestUi(request);
      }
    }());
  };

  localServer.onFileTransferStarted = (fileMsg) {
    storageService.unhideChatPeer(fileMsg.senderId);
    notificationService.resetTransferNotificationState(fileMsg.id);
    activeIncomingFiles[fileMsg.id] = fileMsg;
    ActiveTransferTracker.updateProgress(
      messageId: fileMsg.id,
      peerId: fileMsg.senderId,
      fileName: fileMsg.fileName ?? 'File',
      fileSize: fileMsg.fileSize ?? 0,
      isUpload: false,
      progress: fileMsg.transferProgress,
      speed: '',
    );
    incomingMessageStream.add(fileMsg);
    unawaited(storageService.updateMessages(fileMsg.senderId, (existing) {
      existing.removeWhere((m) => m.id == fileMsg.id);
      existing.add(fileMsg);
      return true;
    }));

    notificationService.showFileTransferProgressNotification(
      messageId: fileMsg.id,
      title: 'Receiving file from ${fileMsg.senderName}',
      fileName: fileMsg.fileName ?? 'File',
      progress: 0.01,
      isUpload: false,
    );
  };

  localServer.onFileProgress = (messageId, progress, speedStr, timeRemaining) {
    final active = activeIncomingFiles[messageId];
    ActiveTransferTracker.updateProgress(
      messageId: messageId,
      peerId: active?.senderId ?? '',
      fileName: active?.fileName ?? 'File',
      fileSize: active?.fileSize ?? 0,
      isUpload: false,
      progress: progress,
      speed: speedStr,
      timeRemaining: timeRemaining,
    );
    if (progress >= 1.0) {
      ActiveTransferTracker.markCompleted(messageId);
    }
    incomingFileProgressStream.add({
      'messageId': messageId,
      'progress': progress,
      'speed': speedStr,
      'timeRemaining': timeRemaining,
      'isUpload': false,
    });
    if (active != null && progress < 1.0) {
      notificationService.showFileTransferProgressNotification(
        messageId: messageId,
        title: 'Receiving file from ${active.senderName}',
        fileName: active.fileName ?? 'File',
        progress: progress,
        speedStr: speedStr,
        timeRemaining: timeRemaining,
        isUpload: false,
      );
    }
  };

  localServer.onFileTransferRejected = (failedMsg, reason) {
    storageService.unhideChatPeer(failedMsg.senderId);
    ActiveTransferTracker.markFailed(
      failedMsg.id,
      reason: reason,
      pausedProgress: 0.0,
      stoppedAt: failedMsg.transferStoppedAt,
    );
    incomingFileStream.add(failedMsg);
    unawaited(storageService.updateMessages(failedMsg.senderId, (existing) {
      final idx = existing.indexWhere((m) => m.id == failedMsg.id);
      if (idx != -1) {
        existing[idx] = failedMsg;
      } else {
        existing.add(failedMsg);
      }
      return true;
    }));
    LiquidGlassToastController.instance.showError(
      reason.toLowerCase().contains('storage')
          ? 'Not Enough Storage'
          : 'Transfer Rejected',
      subtitle: reason,
    );
  };

  localServer.onTransferCancelled = (messageId, reason, pausedProgress, stoppedAt) {
    activeIncomingFiles.remove(messageId);
    pendingFileRequests.remove(messageId);
    LiquidGlassPushController.instance.dismiss('req_$messageId');
    dismissFileRequestDialog(messageId);
    notificationService.cancelFileRequestNotification(messageId);
    ActiveTransferTracker.markCancelled(
      messageId,
      reason: reason,
      pausedProgress: pausedProgress,
      stoppedAt: stoppedAt,
    );
    transferService.cancelUploadLocally(messageId);
    notificationService.cancelFileTransferNotification(messageId);
    if (reason.toLowerCase().contains('storage') ||
        reason.toLowerCase().contains('space')) {
      LiquidGlassToastController.instance.showError(
        'Not Enough Storage',
        subtitle: reason,
      );
    }
    incomingFileCancelStream.add({
      'messageId': messageId,
      'reason': reason,
      'pausedProgress': pausedProgress,
      'stoppedAt': stoppedAt?.toIso8601String(),
    });
  };

  localServer.onTransferCacheDiscarded = (messageId, reason, senderId, fileName, fileSize) {
    activeIncomingFiles.remove(messageId);
    pendingFileRequests.remove(messageId);
    LiquidGlassPushController.instance.dismiss('req_$messageId');
    dismissFileRequestDialog(messageId);
    notificationService.cancelFileRequestNotification(messageId);
    ActiveTransferTracker.markCancelled(
      messageId,
      reason: reason,
      pausedProgress: 0.0,
      cacheCleared: true,
    );
    transferService.cancelUploadLocally(messageId);
    notificationService.cancelFileTransferNotification(messageId);
    final peerKeys = senderId.isNotEmpty
        ? <String>[senderId]
        : storageService.getChatPeerIds();
    for (final pKey in peerKeys) {
      unawaited(storageService.updateMessages(pKey, (existing) {
        final hasOtherActiveSameFile = fileName.isNotEmpty &&
            existing.any((m) =>
                m.id != messageId &&
                m.type == MessageType.file &&
                m.fileName == fileName &&
                (fileSize <= 0 || m.fileSize == fileSize) &&
                m.status == MessageStatus.sending);
        bool changed = false;
        for (final m in existing) {
          final matchesId = m.id == messageId;
          final matchesStoppedSameFile = !hasOtherActiveSameFile &&
              fileName.isNotEmpty &&
              m.type == MessageType.file &&
              m.fileName == fileName &&
              (fileSize <= 0 || m.fileSize == fileSize) &&
              (m.status == MessageStatus.failed ||
                  m.status == MessageStatus.cancelled);
          if (matchesId || matchesStoppedSameFile) {
            m.status = MessageStatus.cancelled;
            m.cancelReason = reason;
            m.cacheCleared = true;
            m.pausedProgress = 0.0;
            m.transferProgress = 0.0;
            m.transferSpeed = null;
            m.timeRemaining = null;
            changed = true;
          }
        }
        return changed;
      }));
    }
    incomingFileCancelStream.add({
      'messageId': messageId,
      'reason': reason,
      'pausedProgress': 0.0,
      'discardCache': true,
      'fileName': fileName,
      'fileSize': fileSize,
      'stoppedAt': DateTime.now().toIso8601String(),
    });
  };

  notificationService.onNotificationCancelTransfer = (messageId) {
    debugPrint('[Main] Notification cancel tapped for transfer: $messageId');
    final activeState = ActiveTransferTracker.get(messageId);
    final peer = (activeState != null && activeState.peerId.isNotEmpty)
        ? networkService.findPeerById(activeState.peerId)
        : null;
    ActiveTransferTracker.markCancelled(messageId, reason: 'Cancelled by you');
    transferService.cancelUploadLocally(messageId);
    localServer.cancelIncomingTransfer(messageId, reason: 'Cancelled from notification');
    if (peer != null) {
      unawaited(transferService.cancelTransfer(
        messageId: messageId,
        peer: peer,
        reason: 'Cancelled from notification',
      ));
    }
    notificationService.cancelFileTransferNotification(messageId);
    incomingFileCancelStream.add({'messageId': messageId, 'reason': 'Cancelled by you'});
  };

  localServer.onFileReceived = (fileMsg) async {
    storageService.unhideChatPeer(fileMsg.senderId);
    ActiveTransferTracker.markCompleted(fileMsg.id);
    activeIncomingFiles.remove(fileMsg.id);
    await notificationService.cancelFileTransferNotification(fileMsg.id);
    incomingFileStream.add(fileMsg);
    unawaited(storageService.updateMessages(fileMsg.senderId, (existing) {
      final idx = existing.indexWhere((m) => m.id == fileMsg.id);
      if (idx != -1) {
        existing[idx] = fileMsg;
      } else {
        existing.add(fileMsg);
      }
      return true;
    }));

    // Native OS (background/unfocused) or Floating Liquid Glass Push Banner (foreground)
    // when the user is NOT actively viewing this conversation.
    unawaited(() async {
      final fg = await isAppInForegroundAsync();
      if (fg && ActiveChatTracker.isChatOpenWith(fileMsg.senderId, assumeForeground: true)) return;
      await notificationService.showFileNotification(
        messageId: fileMsg.id,
        senderName: fileMsg.senderName,
        fileName: fileMsg.fileName ?? 'File',
        fileSizeStr: fileMsg.formattedFileSize,
        filePath: fileMsg.filePath ?? '',
        senderId: fileMsg.senderId,
        showInAppBanner: fg,
        showSystemNotification: !fg,
      );
    }());
  };

  localServer.onReceiptReceived = (readerId, messageIds) {
    incomingReceiptStream.add({'readerId': readerId, 'messageIds': messageIds});
    if (messageIds.isEmpty) return;
    unawaited(storageService.updateMessages(readerId, (existing) {
      bool changed = false;
      for (final m in existing) {
        if (m.isMe &&
            (m.status == MessageStatus.delivered ||
                m.status == MessageStatus.sent ||
                m.status == MessageStatus.sending ||
                m.status == MessageStatus.failed) &&
            messageIds.contains(m.id)) {
          m.status = MessageStatus.read;
          changed = true;
        }
      }
      return changed;
    }));
  };

  localServer.onMessageDeleted = (messageId, senderId) {
    incomingDeleteStream.add({'messageId': messageId, 'peerId': senderId});
    storageService.markMessageDeletedForEveryone(senderId, messageId);
  };

  localServer.onTypingStatusChanged = (senderId, isTyping, remoteIp) {
    incomingTypingStream.add({'peerId': senderId, 'isTyping': isTyping, 'ip': remoteIp});
  };

  callService.onCallActiveChanged = (active) {
    networkService.setCallActive(active);
    bleService.setCallActive(active);
  };
  callService.onCallEnded = (reason) {
    LiquidGlassToastController.instance.showInfo(
      'Call Ended',
      subtitle: reason,
    );
  };
  callService.onCallLogged = (callMsg) {
    final peerId = callMsg.isMe ? callMsg.receiverId : callMsg.senderId;
    if (peerId.isEmpty) return;
    storageService.unhideChatPeer(peerId);
    incomingMessageStream.add(callMsg);
    unawaited(storageService.updateMessages(peerId, (existing) {
      if (existing.any((m) => m.id == callMsg.id)) return false;
      existing.add(callMsg);
      return true;
    }));
  };

  localServer.shouldRejectLateAnswer = (signal) {
    final callerId = signal['callerId']?.toString() ?? '';
    final matchesActive = callerId.isEmpty || callService.activePeer?.id == callerId;
    if (callService.state == CallState.connected && matchesActive) {
      return false;
    }
    return callService.state != CallState.outgoing || !matchesActive;
  };
  localServer.canAutoAnswerOffer = (signal) {
    if (callService.state != CallState.idle &&
        callService.state != CallState.ended) {
      return false;
    }
    final callerId = signal['callerId']?.toString() ?? '';
    return networkService.peers.any((p) => p.id == callerId);
  };

  int callNotifGen = 0;
  localServer.onCallSignal = (signal) {
    final action = signal['action'] as String? ?? '';
    final callerName = signal['callerName'] as String? ?? 'Wi-Fi Peer';
    final callerId = (signal['callerId'] ?? '').toString();
    final isVidCall = signal['isVideo'] == true;
    final isTrusted = signal['_isTrustedCaller'] != false;
    final isKnownActivePeer = networkService.peers.any((p) => p.id == callerId);
    final isBusy = callService.state != CallState.idle &&
        callService.state != CallState.ended;
    final willAutoAnswer = action == 'offer' &&
        storageService.settings.autoAnswerCalls &&
        !isVidCall &&
        isTrusted &&
        isKnownActivePeer &&
        !isBusy;

    callService.handleIncomingSignal(signal, networkService.peers);

    if (action == 'offer') {
      final gen = ++callNotifGen;
      unawaited(() async {
        final isForeground = await isAppInForegroundAsync();
        if (gen != callNotifGen) return;
        if (!isForeground) {
          final curState = callService.state;
          final showAutoAnswered = willAutoAnswer && curState == CallState.connected;
          if (curState == CallState.incoming || showAutoAnswered) {
            if (Platform.isWindows) {
              await notificationService.bringDesktopWindowToFront();
            }
            if (gen != callNotifGen) return;
            await notificationService.showCallNotification(
              callerName: callerName,
              isVideo: isVidCall,
              isAutoAnswered: showAutoAnswered,
            );
          }
        }
      }());
    } else if (action == 'end' || action == 'reject' || action == 'decline') {
      callNotifGen++;
      notificationService.cancelCallNotification();
    }
  };

  // Wire optional Hybrid Bluetooth LE Mesh events
  bleService.onBlePeerAnnounced = (peer, {int? rssi}) {
    if (rssi != null) peer.rssi = rssi;
    networkService.upsertBlePeer(peer);
  };
  bleService.onBleMessageReceived = (msg) {
    storageService.unhideChatPeer(msg.senderId);
    incomingMessageStream.add(msg);
    unawaited(storageService.updateMessages(msg.senderId, (existing) {
      if (existing.any((m) => m.id == msg.id)) return false;
      existing.add(msg);
      return true;
    }));
    unawaited(() async {
      final fg = await isAppInForegroundAsync();
      if (fg && ActiveChatTracker.isChatOpenWith(msg.senderId, assumeForeground: true)) {
        unawaited(bleService.sendReadReceipt(peerId: msg.senderId, messageIds: [msg.id]));
        return;
      }
      await notificationService.showMessageNotification(
        messageId: msg.id,
        senderName: msg.senderName,
        content: msg.content,
        senderId: msg.senderId,
        transport: 'bluetooth',
        showInAppBanner: fg,
        showSystemNotification: !fg,
      );
    }());
  };
  bleService.onBleReceiptReceived = (readerId, messageIds) {
    localServer.onReceiptReceived?.call(readerId, messageIds);
  };
  bleService.onBleTypingReceived = (senderId, isTyping) {
    localServer.onTypingStatusChanged?.call(senderId, isTyping, '');
  };
  bleService.onBleDeliveryAckFromPeer = (messageId, peerId) {
    localServer.removePendingMessage(peerId, messageId);
    incomingReceiptStream.add({
      'readerId': peerId,
      'messageIds': [messageId],
      'isDeliveryAck': true,
    });
    unawaited(storageService.updateMessages(peerId, (existing) {
      bool changed = false;
      for (final m in existing) {
        if (m.id == messageId &&
            m.isMe &&
            (m.status == MessageStatus.sending ||
                m.status == MessageStatus.sent ||
                m.status == MessageStatus.failed)) {
          m.status = MessageStatus.delivered;
          changed = true;
        }
      }
      return changed;
    }));
  };

  localServer.onRemoteVideoFrame = (bytes) {
    callService.handleRemoteVideoFrame(bytes);
  };

  Future<void> syncWakeInboxAndLaunch() async {
    try {
      final cachedMsgs = await NativeAudioService.consumeCachedWakeMessages();
      for (final raw in cachedMsgs) {
        final senderId = raw['senderId']?.toString() ?? '';
        if (senderId.isEmpty || senderId == storageService.settings.deviceId) {
          continue;
        }
        final msg = ChatMessage(
          id: raw['id']?.toString() ??
              DateTime.now().microsecondsSinceEpoch.toString(),
          senderId: senderId,
          senderName: raw['senderName']?.toString() ?? 'Peer',
          receiverId: storageService.settings.deviceId,
          type: MessageType.text,
          content: raw['content']?.toString() ?? '',
          timestamp: DateTime.tryParse(raw['timestamp']?.toString() ?? '') ??
              DateTime.now(),
          isMe: false,
          status: MessageStatus.received,
          isRead: false,
        );
        await storageService.unhideChatPeer(senderId);
        await storageService.updateMessages(senderId, (existing) {
          if (existing.any((m) => m.id == msg.id)) return false;
          existing.add(msg);
          return true;
        });
        incomingMessageStream.add(msg);
      }

      final launch = await NativeAudioService.consumePendingWakeLaunch();
      if (launch != null) {
        final kind = launch['kind']?.toString() ?? '';
        final senderId = launch['senderId']?.toString() ?? '';
        if (kind == 'call' && senderId.isNotEmpty) {
          final existing = networkService.findPeerById(senderId);
          final ip = (launch['senderIp']?.toString() ?? '').trim();
          final port = (launch['senderPort'] as num?)?.toInt() ??
              storageService.settings.httpPort;
          final peer = existing ??
              PeerDevice(
                id: senderId,
                name: launch['senderName']?.toString() ?? 'Tap Send Peer',
                ip: ip,
                port: port,
                platform: 'android',
                lastSeen: DateTime.now(),
                hasApp: true,
              );
          if (ip.isNotEmpty) {
            peer.ip = ip;
          }
          await callService.handleWakeCallLaunch(
            peer: peer,
            isVideo: launch['isVideo'] == true,
            autoAccept: launch['autoAccept'] == true,
            callId: launch['callId']?.toString(),
          );
        } else if (kind == 'chat' && senderId.isNotEmpty) {
          if (!securityService.isLocked) {
            notificationOpenChatStream.add(senderId);
          }
        }
      }
    } catch (_) {}
  }

  Future<void> drainTrayInbox() async {
    if (!Platform.isWindows) return;
    try {
      final items = await notificationService.consumeTrayInbox();
      if (items.isEmpty) return;
      for (final raw in items) {
        final kind = raw['kind']?.toString() ?? '';
        if (kind == 'message') {
          final senderId = raw['senderId']?.toString() ?? '';
          if (senderId.isEmpty || senderId == storageService.settings.deviceId) {
            continue;
          }
          final msg = ChatMessage(
            id: raw['id']?.toString() ??
                DateTime.now().microsecondsSinceEpoch.toString(),
            senderId: senderId,
            senderName: raw['senderName']?.toString() ?? 'Peer',
            receiverId: storageService.settings.deviceId,
            type: MessageType.text,
            content: raw['content']?.toString() ?? '',
            timestamp: DateTime.now(),
            isMe: false,
            status: MessageStatus.received,
            isRead: false,
          );
          await storageService.unhideChatPeer(senderId);
          await storageService.updateMessages(senderId, (existing) {
            if (existing.any((m) => m.id == msg.id)) return false;
            existing.add(msg);
            return true;
          });
          incomingMessageStream.add(msg);
        } else if (kind == 'receipt') {
          final readerId = raw['readerId']?.toString() ?? '';
          final ids = (raw['messageIds'] as List<dynamic>?)
                  ?.map((e) => e.toString())
                  .toList() ??
              const <String>[];
          if (readerId.isNotEmpty && ids.isNotEmpty) {
            localServer.onReceiptReceived?.call(readerId, ids);
          }
        } else if (kind == 'delete') {
          final messageId = raw['messageId']?.toString() ?? '';
          final senderId = raw['senderId']?.toString() ?? '';
          if (messageId.isNotEmpty && senderId.isNotEmpty) {
            localServer.onMessageDeleted?.call(messageId, senderId);
          }
        } else if (kind == 'cancel') {
          final messageId = raw['messageId']?.toString() ?? '';
          final senderId = raw['senderId']?.toString() ?? '';
          final fileName = raw['fileName']?.toString();
          final discard = raw['discardCache'] == true;
          if (messageId.isNotEmpty) {
            localServer.cancelIncomingTransfer(
              messageId,
              reason: discard
                  ? 'Cancelled by peer · cache deleted'
                  : 'Cancelled by peer',
              discardCache: discard,
              senderId: senderId,
              fileName: fileName,
            );
          }
        }
      }
    } catch (_) {}
  }

  final windowVisibleNotifier = ValueNotifier<bool>(true);

  if (Platform.isWindows) {
    notificationService.onWindowVisibilityChanged = (visible) {
      windowVisibleNotifier.value = visible;
      networkService.setLowPowerBackground(!visible);
      bleService.setLowPowerBackground(!visible);
      if (visible) {
        unawaited(networkService.scanSubnetForWifiDevices(force: false));
      }
      if (visible && pendingFileRequests.isNotEmpty) {
        for (final req in pendingFileRequests.values.toList(growable: false)) {
          presentFileRequestUi(req);
        }
      }
    };
    networkService.onWifiStateChanged = (connected) {
      bleService.setWifiConnected(connected);
    };
  }

  final widgetActionStream = StreamController<String>.broadcast();
  Future<void> syncHomeWidget() async {
    if (!Platform.isAndroid) return;
    final count = networkService.totalConnectedDevicesCount;
    final wifi = networkService.isWifiConnected;
    final statusText = count > 0
        ? '$count nearby ${count == 1 ? 'peer' : 'peers'}'
        : (wifi ? 'Ready · Wi-Fi LAN' : 'Ready · Tap to scan');
    await NativeAudioService.updateHomeWidget(
      statusText: statusText,
      peerCount: count,
      wifiConnected: wifi,
    );
  }
  int lastWidgetPeers = -1;
  bool lastWidgetWifi = false;
  networkService.addListener(() {
    if (!Platform.isAndroid) return;
    final count = networkService.totalConnectedDevicesCount;
    final wifi = networkService.isWifiConnected;
    if (count != lastWidgetPeers || wifi != lastWidgetWifi) {
      lastWidgetPeers = count;
      lastWidgetWifi = wifi;
      unawaited(syncHomeWidget());
    }
  });
  Future<void> checkPendingWidgetAction() async {
    if (!Platform.isAndroid) return;
    final action = await NativeAudioService.consumePendingWidgetAction();
    if (action != null && action.isNotEmpty) {
      widgetActionStream.add(action);
    }
  }
  unawaited(syncHomeWidget());
  unawaited(checkPendingWidgetAction());

  runApp(TapSendApp(
    storageService: storageService,
    networkService: networkService,
    localServer: localServer,
    transferService: transferService,
    callService: callService,
    bleService: bleService,
    securityService: securityService,
    incomingMessageStream: incomingMessageStream,
    incomingFileStream: incomingFileStream,
    incomingReceiptStream: incomingReceiptStream,
    incomingDeleteStream: incomingDeleteStream,
    incomingFileProgressStream: incomingFileProgressStream,
    incomingFileCancelStream: incomingFileCancelStream,
    incomingTypingStream: incomingTypingStream,
    notificationOpenChatStream: notificationOpenChatStream,
    widgetActionStream: widgetActionStream,
    onCheckWidgetAction: checkPendingWidgetAction,
    onFlushPeerOutbox: flushOutboxForPeer,
    onWakeSync: syncWakeInboxAndLaunch,
    windowVisibleListenable: windowVisibleNotifier,
  ));

  // Start notification, security & P2P server immediately (works both interactively
  // and headlessly when TapSendService wakes in the background).
  unawaited(() async {
    await notificationService.init();
    await securityService.init();
    await localServer.start();
    if (Platform.isWindows) {
      await drainTrayInbox();
    }
    networkService.start();
    final isForeground =
        WidgetsBinding.instance.lifecycleState == null ||
            WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;
    if (Platform.isAndroid && isForeground) {
      try {
        await [
          Permission.bluetoothConnect,
          Permission.bluetoothScan,
          Permission.bluetoothAdvertise,
        ].request();
      } catch (_) {}
    }
    if (Platform.isAndroid) {
      if (storageService.settings.isBluetoothHybridEnabled) {
        final knownPeersMap = <String, String>{
          for (final p in storageService.getKnownPeersSync())
            if (p.hasApp && p.id.isNotEmpty) p.id: p.name,
        };
        await NativeAudioService.registerBleWake(
          deviceId: storageService.settings.deviceId,
          deviceName: storageService.settings.deviceName,
          httpPort: localServer.boundPort,
          peers: knownPeersMap,
        );
      } else {
        await NativeAudioService.unregisterBleWake();
      }
      await syncWakeInboxAndLaunch();
    }
    if (Platform.isAndroid) {
      await NativeAudioService.setBleMeshPersistent(
        storageService.settings.persistentBleService &&
            storageService.settings.isBluetoothHybridEnabled,
      );
    }
    if (storageService.settings.isBluetoothHybridEnabled) {
      await bleService.start(requestPermissions: isForeground);
      if (Platform.isWindows) {
        bleService.setWifiConnected(networkService.isWifiConnected);
      }
      bleService.broadcastAnnouncement(localIp: networkService.myLocalIp);
    }
  }());
}

class TapSendApp extends StatefulWidget {
  final StorageService storageService;
  final NetworkService networkService;
  final LocalServer localServer;
  final TransferService transferService;
  final CallService callService;
  final HybridBleService? bleService;
  final SecurityService securityService;
  final StreamController<ChatMessage> incomingMessageStream;
  final StreamController<ChatMessage> incomingFileStream;
  final StreamController<dynamic> incomingReceiptStream;
  final StreamController<Map<String, String>> incomingDeleteStream;
  final StreamController<Map<String, dynamic>> incomingFileProgressStream;
  final StreamController<dynamic> incomingFileCancelStream;
  final StreamController<Map<String, dynamic>> incomingTypingStream;
  final StreamController<String> notificationOpenChatStream;
  final StreamController<String>? widgetActionStream;
  final Future<void> Function()? onCheckWidgetAction;
  final Future<void> Function(PeerDevice peer)? onFlushPeerOutbox;
  final Future<void> Function()? onWakeSync;
  final ValueListenable<bool>? windowVisibleListenable;

  const TapSendApp({
    super.key,
    required this.storageService,
    required this.networkService,
    required this.localServer,
    required this.transferService,
    required this.callService,
    this.bleService,
    required this.securityService,
    required this.incomingMessageStream,
    required this.incomingFileStream,
    required this.incomingReceiptStream,
    required this.incomingDeleteStream,
    required this.incomingFileProgressStream,
    required this.incomingFileCancelStream,
    required this.incomingTypingStream,
    required this.notificationOpenChatStream,
    this.widgetActionStream,
    this.onCheckWidgetAction,
    this.onFlushPeerOutbox,
    this.onWakeSync,
    this.windowVisibleListenable,
  });

  @override
  State<TapSendApp> createState() => _TapSendAppState();
}

class _TapSendAppState extends State<TapSendApp> with WidgetsBindingObserver {
  bool _isCallScreenOpen = false;
  bool _callScreenRetryScheduled = false;
  bool _isResumingOutbox = false;
  String? _deferredNotificationPeerId;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    widget.storageService.addListener(_onSettingsChanged);
    widget.callService.addListener(_onCallStateChanged);
    widget.securityService.addListener(_onSecurityChanged);
    NotificationService().allowedSaveDirectory = widget.storageService.settings.saveDirectory;
    NotificationService().onNotificationChatTap = (peerId) {
      if (peerId.isEmpty) return;
      if (widget.securityService.isLocked) {
        _deferredNotificationPeerId = peerId;
        return;
      }
      widget.notificationOpenChatStream.add(peerId);
    };
    NotificationService().onNotificationCallTap = () {
      final st = widget.callService.state;
      if (st == CallState.idle || st == CallState.ended) return;
      widget.callService.restoreCall();
      _onCallStateChanged();
    };
    if (widget.callService.state != CallState.idle &&
        widget.callService.state != CallState.ended) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _onCallStateChanged();
      });
    }
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    final foregroundNow = lifecycle == null ||
        lifecycle == AppLifecycleState.resumed ||
        lifecycle == AppLifecycleState.inactive;
    final activeNow = foregroundNow ||
        ActiveTransferTracker.hasActiveTransfers ||
        widget.callService.state != CallState.idle;
    if (widget.storageService.settings.runInBackground && activeNow) {
      NativeAudioService.startBackgroundService();
    } else if (!widget.storageService.settings.runInBackground) {
      NativeAudioService.stopBackgroundService();
    } else {
      NativeAudioService.stopBackgroundServiceIfIdle();
    }
  }

  void _onSecurityChanged() {
    if (!widget.securityService.isLocked && _deferredNotificationPeerId != null) {
      final peerId = _deferredNotificationPeerId!;
      _deferredNotificationPeerId = null;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && !widget.securityService.isLocked) {
          widget.notificationOpenChatStream.add(peerId);
        }
      });
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    NotificationService().onNotificationChatTap = null;
    NotificationService().onNotificationCallTap = null;
    NotificationService().onWindowVisibilityChanged = null;
    widget.networkService.onWifiStateChanged = null;
    widget.storageService.removeListener(_onSettingsChanged);
    widget.callService.removeListener(_onCallStateChanged);
    widget.securityService.removeListener(_onSecurityChanged);
    widget.incomingMessageStream.close();
    widget.incomingFileStream.close();
    widget.incomingReceiptStream.close();
    widget.incomingDeleteStream.close();
    widget.incomingFileProgressStream.close();
    widget.incomingFileCancelStream.close();
    widget.incomingTypingStream.close();
    widget.notificationOpenChatStream.close();
    widget.widgetActionStream?.close();
    unawaited(widget.localServer.stop());
    widget.transferService.dispose();
    widget.networkService.dispose();
    widget.callService.dispose();
    widget.bleService?.dispose();
    widget.securityService.dispose();
    super.dispose();
  }

  void _onCallStateChanged() {
    final state = widget.callService.state;
    final isIncomingCall = state == CallState.incoming ||
        (state == CallState.connected && widget.callService.incomingCallerName != null);

    if (isIncomingCall && mounted && !_isCallScreenOpen && !widget.callService.isMinimized) {
      final nav = rootNavigatorKey.currentState;
      if (nav == null) {
        if (!_callScreenRetryScheduled) {
          _callScreenRetryScheduled = true;
          WidgetsBinding.instance.addPostFrameCallback((_) {
            _callScreenRetryScheduled = false;
            if (mounted) _onCallStateChanged();
          });
        }
        return;
      }
      _isCallScreenOpen = true;
      NotificationService().cancelCallNotification();
      nav.push(
        LiquidGlassPageRoute(
          settings: const RouteSettings(name: '/call'),
          builder: (_) => CallScreen(
            callService: widget.callService,
            peer: widget.callService.activePeer,
          ),
        ),
      ).then((_) {
        _isCallScreenOpen = false;
        NotificationService().cancelCallNotification();
      });
    }
  }

  void _onSettingsChanged() {
    NotificationService().allowedSaveDirectory = widget.storageService.settings.saveDirectory;
    if (mounted) setState(() {});
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      if (Platform.isAndroid) {
        widget.networkService.setLowPowerBackground(false);
        widget.bleService?.setLowPowerBackground(false);
      }
      widget.networkService.broadcastNow();
      widget.networkService.scanSubnetForWifiDevices(force: true);
      _flushPendingOutbox();
      if (widget.onWakeSync != null) {
        unawaited(widget.onWakeSync!());
      }
      if (widget.onCheckWidgetAction != null) {
        unawaited(widget.onCheckWidgetAction!());
      }
      if (widget.storageService.settings.runInBackground) {
        NativeAudioService.startBackgroundService();
      }
    } else if (state == AppLifecycleState.detached) {
      if (!widget.storageService.settings.runInBackground) {
        widget.networkService.broadcastOffline();
      }
      if (!ActiveTransferTracker.hasActiveTransfers &&
          widget.callService.state == CallState.idle) {
        NativeAudioService.stopBackgroundServiceIfIdle();
      }
    }
    if (state == AppLifecycleState.paused || state == AppLifecycleState.hidden) {
      if (Platform.isAndroid) {
        widget.networkService.setLowPowerBackground(true);
        widget.bleService?.setLowPowerBackground(true);
      }
      if (!ActiveTransferTracker.hasActiveTransfers &&
          widget.callService.state == CallState.idle) {
        NativeAudioService.stopBackgroundServiceIfIdle();
      }
      if (widget.storageService.settings.isAppLockEnabled &&
          widget.storageService.settings.isImmediateLockEnabled) {
        widget.securityService.lock();
      }
    }
  }

  Future<void> _flushPendingOutbox() async {
    if (_isResumingOutbox) return;
    _isResumingOutbox = true;
    try {
      for (final p in widget.networkService.onlinePeers) {
        if (widget.onFlushPeerOutbox != null) {
          await widget.onFlushPeerOutbox!(p);
        }
      }
    } catch (_) {
    } finally {
      _isResumingOutbox = false;
    }
  }

  ThemeMode get _currentThemeMode {
    switch (widget.storageService.settings.themeMode) {
      case 'light':
        return ThemeMode.light;
      case 'dark':
        return ThemeMode.dark;
      default:
        return ThemeMode.system;
    }
  }

  @override
  Widget build(BuildContext context) {
    final accentKey = widget.storageService.settings.accentColorKey;
    ClayTheme.activeAccentKey = accentKey;
    LiquidGlassTheme.activeAccentKey = accentKey;

    return MaterialApp(
      navigatorKey: rootNavigatorKey,
      title: 'Tap Send',
      debugShowCheckedModeBanner: false,
      theme: LiquidGlassTheme.getLightTheme(accentKey),
      darkTheme: LiquidGlassTheme.getDarkTheme(accentKey),
      themeMode: _currentThemeMode,
      themeAnimationDuration: const Duration(milliseconds: 320),
      themeAnimationCurve: Curves.easeInOutCubic,
      scrollBehavior: const MaterialScrollBehavior().copyWith(
        physics: Platform.isIOS
            ? const BouncingScrollPhysics(parent: AlwaysScrollableScrollPhysics())
            : const ClampingScrollPhysics(parent: AlwaysScrollableScrollPhysics()),
      ),
      builder: (context, child) {
        final content = GlassBackdropBoundary(
          maxPixelRatio: 1.0,
          minCaptureInterval: const Duration(milliseconds: 50),
          shouldCapture: () =>
              LiquidGlassToastController.instance.hasActiveToasts ||
              LiquidGlassPushController.instance.current != null,
          captureRegion: (sceneSize) {
            final captureH = math.min(sceneSize.height, 420.0);
            return Rect.fromLTRB(0.0, 0.0, sceneSize.width, captureH);
          },
          overlay: AnimatedBuilder(
            animation: widget.securityService,
            builder: (context, _) {
              if (widget.securityService.isLocked) {
                return const SizedBox.shrink();
              }
              return Stack(
                fit: StackFit.expand,
                children: [
                  const LiquidGlassToastOverlay(),
                  const LiquidGlassPushOverlay(),
                  FloatingCallOverlay(
                    callService: widget.callService,
                    onTap: () {
                      if (_isCallScreenOpen) return;
                      final nav = rootNavigatorKey.currentState;
                      if (nav == null) return;
                      _isCallScreenOpen = true;
                      final peer = widget.callService.activePeer;
                      widget.callService.restoreCall();
                      nav.push(
                        LiquidGlassPageRoute(
                          settings: const RouteSettings(name: '/call'),
                          builder: (_) => CallScreen(
                            callService: widget.callService,
                            peer: peer,
                          ),
                        ),
                      ).then((_) {
                        _isCallScreenOpen = false;
                      });
                    },
                  ),
                ],
              );
            },
          ),
          child: child ?? const SizedBox.shrink(),
        );
        final visListenable = widget.windowVisibleListenable;
        if (visListenable == null) return content;
        return ValueListenableBuilder<bool>(
          valueListenable: visListenable,
          builder: (context, isVisible, inner) => TickerMode(
            enabled: isVisible,
            child: inner!,
          ),
          child: content,
        );
      },
      home: AnimatedBuilder(
        animation: widget.securityService,
        builder: (context, _) {
          return AnimatedSwitcher(
            duration: const Duration(milliseconds: 320),
            switchInCurve: const Cubic(0.22, 1.0, 0.36, 1.0),
            switchOutCurve: Curves.easeInCubic,
            transitionBuilder: (child, anim) => FadeTransition(
              opacity: anim,
              child: ScaleTransition(
                scale: Tween<double>(begin: 0.96, end: 1.0).animate(anim),
                child: child,
              ),
            ),
            child: widget.securityService.isLocked
                ? LockScreen(
                    key: const ValueKey('app_lock_screen'),
                    securityService: widget.securityService,
                  )
                : HomeScreen(
                    key: const ValueKey('app_home_screen'),
                    storageService: widget.storageService,
                    networkService: widget.networkService,
                    localServer: widget.localServer,
                    transferService: widget.transferService,
                    callService: widget.callService,
                    bleService: widget.bleService,
                    securityService: widget.securityService,
                    incomingMessageStream: widget.incomingMessageStream,
                    incomingFileStream: widget.incomingFileStream,
                    incomingReceiptStream: widget.incomingReceiptStream,
                    incomingDeleteStream: widget.incomingDeleteStream,
                    incomingFileProgressStream: widget.incomingFileProgressStream,
                    incomingFileCancelStream: widget.incomingFileCancelStream,
                    incomingTypingStream: widget.incomingTypingStream,
                    notificationOpenChatStream: widget.notificationOpenChatStream.stream,
                    widgetActionStream: widget.widgetActionStream?.stream,
                    onThemeChanged: () => setState(() {}),
                  ),
          );
        },
      ),
    );
  }
}
