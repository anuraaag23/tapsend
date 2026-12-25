import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:open_filex/open_filex.dart';
import 'active_chat_tracker.dart';
import 'native_audio_service.dart';
import '../models/chat_message.dart';
import '../theme/liquid_glass_theme.dart';
import '../ui/widgets/liquid_glass_push_overlay.dart';
import '../ui/widgets/liquid_glass_toast_overlay.dart';

class NotificationService {
  static final NotificationService _instance = NotificationService._internal();
  factory NotificationService() => _instance;
  NotificationService._internal();

  final FlutterLocalNotificationsPlugin _notificationsPlugin =
      FlutterLocalNotificationsPlugin();

  static const MethodChannel _winDesktopChannel =
      MethodChannel('com.tapsend.app/win_desktop');
  static bool get _isWindows => !kIsWeb && Platform.isWindows;

  bool _initialized = false;
  Future<void>? _initFuture;
  NotificationResponse? _pendingLaunchResponse;

  /// Notifies listeners when the Windows desktop window gains/loses foreground focus.
  final ValueNotifier<bool> desktopFocusedListenable = ValueNotifier<bool>(true);

  /// Returns true only when Tap Send is actively visible & focused on screen.
  /// On Windows desktop, Flutter's lifecycleState can stay `resumed` while behind
  /// other apps or minimized, so we query the native Win32 foreground HWND.
  Future<bool> isDesktopWindowFocused() async {
    if (_isWindows) {
      try {
        final focused = await _winDesktopChannel.invokeMethod<bool>('isWindowFocused');
        final val = focused ?? false;
        desktopFocusedListenable.value = val;
        return val;
      } catch (_) {
        return false;
      }
    }
    return WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;
  }

  /// Returns true when the desktop window is visible on screen (not minimized/hidden in tray),
  /// even if unfocused behind another window.
  Future<bool> isDesktopWindowVisible() async {
    if (_isWindows) {
      try {
        final vis = await _winDesktopChannel.invokeMethod<bool>('isWindowVisible');
        return vis ?? false;
      } catch (_) {
        return false;
      }
    }
    return WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;
  }

  Future<void> bringDesktopWindowToFront() async {
    if (!_isWindows) return;
    try {
      await _winDesktopChannel.invokeMethod<bool>('bringToFront');
    } catch (_) {}
  }

  /// Drains any background events queued by the lightweight native tray daemon
  /// (`tray_inbox.jsonl`) while the Flutter UI process was closed.
  Future<List<Map<String, dynamic>>> consumeTrayInbox() async {
    if (!_isWindows) return const <Map<String, dynamic>>[];
    try {
      final raw = await _winDesktopChannel.invokeMethod<String>('consumeTrayInbox');
      if (raw == null || raw.isEmpty) return const <Map<String, dynamic>>[];
      final items = <Map<String, dynamic>>[];
      for (final line in raw.split('\n')) {
        final trimmed = line.trim();
        if (trimmed.isEmpty) continue;
        try {
          final decoded = jsonDecode(trimmed);
          if (decoded is Map<String, dynamic>) {
            items.add(decoded);
          }
        } catch (_) {}
      }
      return items;
    } catch (_) {
      return const <Map<String, dynamic>>[];
    }
  }

  Future<bool> isLaunchAtStartupEnabled() async {
    if (!_isWindows) return false;
    try {
      final enabled =
          await _winDesktopChannel.invokeMethod<bool>('isLaunchAtStartupEnabled');
      return enabled ?? false;
    } catch (_) {
      return false;
    }
  }

  Future<bool> setLaunchAtStartup(bool enabled) async {
    if (!_isWindows) return false;
    try {
      final ok = await _winDesktopChannel.invokeMethod<bool>(
        'setLaunchAtStartup',
        {'enabled': enabled},
      );
      return ok ?? false;
    } catch (_) {
      return false;
    }
  }

  Future<void> _showWindowsToast({
    required int id,
    required String title,
    required String body,
    required String payload,
    String scenario = 'default',
  }) async {
    try {
      await _winDesktopChannel.invokeMethod<bool>('showToast', {
        'id': 'ts_$id',
        'title': title,
        'body': body,
        'payload': payload,
        'scenario': scenario,
      });
    } catch (e) {
      debugPrint('Error showing Windows toast: $e');
    }
  }

  Future<void> _cancelWindowsToast(int id) async {
    try {
      await _winDesktopChannel.invokeMethod<bool>('cancelToast', {
        'id': 'ts_$id',
      });
    } catch (_) {}
  }
  void Function(String peerId)? _onNotificationChatTap;
  void Function(String peerId)? get onNotificationChatTap => _onNotificationChatTap;
  set onNotificationChatTap(void Function(String peerId)? handler) {
    _onNotificationChatTap = handler;
    final pending = _pendingLaunchResponse;
    if (handler != null && pending != null) {
      _pendingLaunchResponse = null;
      Future.microtask(() => _onNotificationTap(pending));
    }
  }
  void Function(String peerId, String replyText)? onNotificationQuickReply;
  void Function(String peerId)? onNotificationMarkRead;
  void Function(String messageId)? onNotificationCancelTransfer;
  void Function(String messageId, bool accepted)? onNotificationFileDecision;
  void Function(bool accepted)? onNotificationCallAction;
  void Function()? onNotificationCallTap;
  void Function(bool visible)? onWindowVisibilityChanged;

  String? allowedSaveDirectory;
  final Map<String, Set<int>> _peerNotificationIds = {};
  final Map<String, List<Message>> _peerMessageHistory = {};
  final Map<String, int> _transferProgressTokens = {};
  final Map<String, int> _lastProgressEmitMs = {};
  final Map<String, int> _lastProgressPercent = {};
  final Map<String, String> _lastProgressLabel = {};
  final Set<String> _finishedTransfers = {};
  static const int _maxTrackedPeers = 40;

  @visibleForTesting
  static String? extractPeerIdFromPayload(String payload) {
    if (payload.isEmpty) return null;
    if (payload.startsWith('{')) {
      try {
        final decoded = jsonDecode(payload);
        if (decoded is Map<String, dynamic>) {
          final id = decoded['peerId']?.toString() ?? '';
          return id.isNotEmpty ? id : null;
        }
      } catch (_) {}
    }
    if (payload.startsWith('peer:')) {
      final id = payload.substring(5);
      return id.isNotEmpty ? id : null;
    }
    final sepIdx = payload.indexOf('|peer:');
    if (sepIdx != -1) {
      final id = payload.substring(sepIdx + 6);
      return id.isNotEmpty ? id : null;
    }
    return null;
  }

  /// Deterministic unsigned 31-bit FNV-1a hash mapped into disjoint ID ranges
  /// so notification slots never collide with `TapSendService` (1001) or Calls (99999).
  static int _slotId(String key, {required int base, required int span}) {
    var hash = 0x811c9dc5;
    for (final unit in utf8.encode(key)) {
      hash ^= unit;
      hash = (hash * 0x01000193) & 0x7fffffff;
    }
    return base + (hash % span);
  }

  void _prunePeerCaches() {
    while (_peerMessageHistory.length > _maxTrackedPeers) {
      _peerMessageHistory.remove(_peerMessageHistory.keys.first);
    }
    while (_peerNotificationIds.length > _maxTrackedPeers) {
      _peerNotificationIds.remove(_peerNotificationIds.keys.first);
    }
  }

  static const String _messageChannelId = 'tapsend_messages_v2';
  static const String _messageChannelName = 'Tap Send Messages';
  static const String _fileChannelId = 'tapsend_files_v2';
  static const String _fileChannelName = 'Tap Send File Transfers';
  static const String _fileProgressChannelId = 'tapsend_file_progress_v2';
  static const String _fileProgressChannelName = 'Tap Send Active Transfers';
  static const String _callChannelId = 'tapsend_calls_v2';
  static const String _callChannelName = 'Tap Send Calls';

  Future<void> init() => _initFuture ??= _doInit().catchError((Object e) {
        _initFuture = null;
        debugPrint('NotificationService init failed, will retry: $e');
      });

  Future<void> _doInit() async {
    if (_initialized) return;

    if (_isWindows) {
      _winDesktopChannel.setMethodCallHandler((call) async {
        if (call.method == 'onNotificationTap') {
          final payload = call.arguments?.toString() ?? '';
          final resp = NotificationResponse(
            notificationResponseType:
                NotificationResponseType.selectedNotification,
            payload: payload,
          );
          if (_onNotificationChatTap != null) {
            _onNotificationTap(resp);
          } else {
            _pendingLaunchResponse = resp;
          }
        } else if (call.method == 'onWindowVisibilityChanged') {
          final visible = call.arguments == true;
          if (!visible) {
            desktopFocusedListenable.value = false;
          }
          onWindowVisibilityChanged?.call(visible);
        } else if (call.method == 'onWindowFocusChanged') {
          desktopFocusedListenable.value = call.arguments == true;
        }
      });
      _initialized = true;
      try {
        final visible =
            await _winDesktopChannel.invokeMethod<bool>('isWindowVisible');
        if (visible == false) {
          desktopFocusedListenable.value = false;
          onWindowVisibilityChanged?.call(false);
        }
      } catch (_) {}
      try {
        final focused =
            await _winDesktopChannel.invokeMethod<bool>('isWindowFocused');
        if (focused != null) {
          desktopFocusedListenable.value = focused;
        }
      } catch (_) {}
      try {
        final launchPayload = await _winDesktopChannel
            .invokeMethod<String>('consumePendingLaunchPayload');
        if (launchPayload != null && launchPayload.isNotEmpty) {
          final resp = NotificationResponse(
            notificationResponseType:
                NotificationResponseType.selectedNotification,
            payload: launchPayload,
          );
          if (_onNotificationChatTap != null) {
            _onNotificationTap(resp);
          } else {
            _pendingLaunchResponse = resp;
          }
        }
      } catch (_) {}
      return;
    }

    const androidSettings = AndroidInitializationSettings('@drawable/ic_notification');

    const darwinSettings = DarwinInitializationSettings(
      requestAlertPermission: true,
      requestBadgePermission: true,
      requestSoundPermission: true,
    );

    const linuxSettings = LinuxInitializationSettings(
      defaultActionName: 'Open Tap Send',
    );

    const windowsSettings = WindowsInitializationSettings(
      appName: 'Tap Send',
      appUserModelId: 'com.tapsend.app',
      guid: '7b5d12a9-c89e-4a6f-9972-2d1487ea93ef',
    );

    const initSettings = InitializationSettings(
      android: androidSettings,
      iOS: darwinSettings,
      macOS: darwinSettings,
      linux: linuxSettings,
      windows: windowsSettings,
    );

    bool initOk = false;
    try {
      await _notificationsPlugin.initialize(
        settings: initSettings,
        onDidReceiveNotificationResponse: _onNotificationTap,
      );
      initOk = true;
    } catch (e) {
      debugPrint('NotificationService init error: $e');
      try {
        const fallbackSettings = InitializationSettings(
          android: AndroidInitializationSettings('@mipmap/ic_launcher'),
          iOS: darwinSettings,
          macOS: darwinSettings,
          linux: linuxSettings,
          windows: windowsSettings,
        );
        await _notificationsPlugin.initialize(
          settings: fallbackSettings,
          onDidReceiveNotificationResponse: _onNotificationTap,
        );
        initOk = true;
      } catch (err) {
        debugPrint('NotificationService fallback init error: $err');
      }
    }

    if (!initOk) {
      _initFuture = null;
      return;
    }

    if (!kIsWeb && Platform.isAndroid) {
      final androidImplementation = _notificationsPlugin
          .resolvePlatformSpecificImplementation<
              AndroidFlutterLocalNotificationsPlugin>();

      if (androidImplementation != null) {
        try {
          await androidImplementation
              .requestNotificationsPermission()
              .timeout(const Duration(seconds: 2));
        } catch (_) {}

        await androidImplementation.createNotificationChannel(
          const AndroidNotificationChannel(
            _messageChannelId,
            _messageChannelName,
            description: 'Incoming instant messages with direct reply & transport context',
            importance: Importance.high,
            enableVibration: true,
            playSound: true,
          ),
        );

        await androidImplementation.createNotificationChannel(
          const AndroidNotificationChannel(
            _fileChannelId,
            _fileChannelName,
            description: 'Direct file transfer progress and completed deliveries',
            importance: Importance.high,
            enableVibration: true,
            playSound: true,
          ),
        );

        await androidImplementation.createNotificationChannel(
          const AndroidNotificationChannel(
            _fileProgressChannelId,
            _fileProgressChannelName,
            description: 'Live file transfer progress bars',
            importance: Importance.low,
            enableVibration: false,
            playSound: false,
            showBadge: false,
          ),
        );

        await androidImplementation.createNotificationChannel(
          const AndroidNotificationChannel(
            _callChannelId,
            _callChannelName,
            description: 'Incoming P2P voice & video calls',
            importance: Importance.max,
            enableVibration: true,
            playSound: true,
          ),
        );
      }
    }

    _initialized = true;

    try {
      final launchDetails = await _notificationsPlugin.getNotificationAppLaunchDetails();
      final launchResp = launchDetails?.notificationResponse;
      if ((launchDetails?.didNotificationLaunchApp ?? false) && launchResp != null) {
        if (_onNotificationChatTap != null) {
          _onNotificationTap(launchResp);
        } else {
          _pendingLaunchResponse = launchResp;
        }
      }
    } catch (_) {}
  }

  @visibleForTesting
  void handleNotificationResponseForTest(NotificationResponse response) =>
      _onNotificationTap(response);

  void _onNotificationTap(NotificationResponse response) {
    if (_isWindows) {
      bringDesktopWindowToFront();
    }
    final payload = response.payload ?? '';
    final actionId = response.actionId;
    final resolvedPeerId = extractPeerIdFromPayload(payload);

    if (actionId == 'cancel_transfer' && payload.startsWith('transfer:')) {
      final msgId = payload.substring(9);
      markTransferFinished(msgId);
      onNotificationCancelTransfer?.call(msgId);
      return;
    }

    if (actionId == 'reply_message' && resolvedPeerId != null) {
      final text = response.input?.trim() ?? '';
      if (text.isNotEmpty) {
        onNotificationQuickReply?.call(resolvedPeerId, text);
      } else {
        onNotificationChatTap?.call(resolvedPeerId);
      }
      return;
    }

    if (actionId == 'mark_read' && resolvedPeerId != null) {
      onNotificationMarkRead?.call(resolvedPeerId);
      cancelPeerNotifications(resolvedPeerId);
      return;
    }

    if (actionId == 'accept_file' && payload.startsWith('file_request:')) {
      onNotificationFileDecision?.call(payload.substring(13), true);
      return;
    }

    if (actionId == 'decline_file' && payload.startsWith('file_request:')) {
      onNotificationFileDecision?.call(payload.substring(13), false);
      return;
    }

    if (actionId == 'accept_call') {
      onNotificationCallAction?.call(true);
      cancelCallNotification();
      return;
    }

    if (actionId == 'decline_call') {
      onNotificationCallAction?.call(false);
      cancelCallNotification();
      return;
    }

    if (actionId == 'open_chat' && resolvedPeerId != null) {
      onNotificationChatTap?.call(resolvedPeerId);
      return;
    }

    if (payload.isEmpty) return;

    if (payload.startsWith('{')) {
      try {
        final decoded = jsonDecode(payload);
        if (decoded is Map<String, dynamic>) {
          final kind = decoded['kind']?.toString() ?? '';
          if (kind == 'file') {
            final filePath = decoded['path']?.toString() ?? '';
            final peerId = decoded['peerId']?.toString();
            if (actionId == 'open_chat' && peerId != null && peerId.isNotEmpty) {
              onNotificationChatTap?.call(peerId);
            } else {
              _openLocalFileOrWarn(filePath, fallbackPeerId: peerId);
            }
            return;
          } else if (kind == 'peer') {
            final peerId = decoded['peerId']?.toString() ?? '';
            if (peerId.isNotEmpty) onNotificationChatTap?.call(peerId);
            return;
          }
        }
      } catch (_) {}
    }

    if (payload.startsWith('call:')) {
      onNotificationCallTap?.call();
      return;
    }

    if (payload.startsWith('file:')) {
      final sepIdx = payload.indexOf('|peer:');
      final filePath = sepIdx != -1 ? payload.substring(5, sepIdx) : payload.substring(5);
      final peerId = sepIdx != -1 ? payload.substring(sepIdx + 6) : null;
      if (actionId == 'open_chat' && peerId != null && peerId.isNotEmpty) {
        onNotificationChatTap?.call(peerId);
      } else {
        _openLocalFileOrWarn(filePath, fallbackPeerId: peerId);
      }
    } else if (resolvedPeerId != null) {
      onNotificationChatTap?.call(resolvedPeerId);
    }
  }

  Future<bool> _isAllowedLocalFilePath(String candidatePath) async {
    final baseDir = allowedSaveDirectory?.trim() ?? '';
    if (baseDir.isEmpty) return false;
    try {
      final rootResolved = await Directory(baseDir).resolveSymbolicLinks();
      final targetResolved = await File(candidatePath).resolveSymbolicLinks();
      final sep = Platform.pathSeparator;
      var rootNorm = rootResolved.endsWith(sep) ? rootResolved : '$rootResolved$sep';
      var targetNorm = targetResolved;
      if (Platform.isWindows) {
        rootNorm = rootNorm.toLowerCase();
        targetNorm = targetNorm.toLowerCase();
      }
      return targetNorm.startsWith(rootNorm);
    } catch (_) {
      return false;
    }
  }

  Future<void> _openLocalFileOrWarn(
    String filePath, {
    String? fallbackPeerId,
  }) async {
    final trimmed = filePath.trim();
    if (trimmed.isNotEmpty &&
        await File(trimmed).exists() &&
        await _isAllowedLocalFilePath(trimmed)) {
      try {
        final result = await OpenFilex.open(trimmed);
        if (result.type == ResultType.done ||
            result.type == ResultType.noAppToOpen) {
          return;
        }
      } catch (_) {}
    }
    LiquidGlassToastController.instance.showError(
      'File Not Found',
      subtitle: 'File not found or deleted from the device.',
    );
    if (fallbackPeerId != null && fallbackPeerId.isNotEmpty) {
      onNotificationChatTap?.call(fallbackPeerId);
    }
  }

  Future<void> showMessageNotification({
    required String messageId,
    required String senderName,
    required String content,
    required String senderId,
    String transport = 'wifi',
    bool showInAppBanner = true,
    bool showSystemNotification = true,
  }) async {
    await init();
    final transportLabel = transport == 'bluetooth' ? 'Bluetooth Mesh' : 'Wi-Fi Direct';

    if (showInAppBanner &&
        !ActiveChatTracker.isChatOpenWith(senderId, assumeForeground: true)) {
      LiquidGlassPushController.instance.show(
        InAppPushNotice(
          id: messageId,
          kind: PushNoticeKind.message,
          title: senderName,
          peerId: senderId,
          subtitle: 'New instant message',
          body: content,
          transportLabel: transport == 'bluetooth' ? 'BLE Mesh' : 'Wi-Fi',
          accentColor: transport == 'bluetooth' ? LiquidGlassTheme.systemCyan : LiquidGlassTheme.primary,
          primaryActionLabel: 'Open Chat',
          onTap: () => onNotificationChatTap?.call(senderId),
          onPrimaryAction: () => onNotificationChatTap?.call(senderId),
        ),
      );
    }

    if (!showSystemNotification) return;

    final history = _peerMessageHistory.putIfAbsent(senderId, () => []);
    final senderPerson = Person(
      name: senderName,
      key: senderId,
      important: true,
    );
    history.add(Message(content, DateTime.now(), senderPerson));
    if (history.length > 6) {
      history.removeAt(0);
    }

    final messagingStyle = MessagingStyleInformation(
      const Person(name: 'You', key: 'me'),
      conversationTitle: '$senderName · $transportLabel',
      groupConversation: false,
      messages: List<Message>.from(history),
    );

    final androidDetails = AndroidNotificationDetails(
      _messageChannelId,
      _messageChannelName,
      channelDescription: 'Incoming instant messages',
      importance: Importance.high,
      priority: Priority.high,
      showWhen: true,
      icon: '@drawable/ic_notification',
      largeIcon: const DrawableResourceAndroidBitmap('@drawable/ic_notification_large'),
      color: const Color(0xFF2D7A5E),
      category: AndroidNotificationCategory.message,
      subText: transportLabel,
      styleInformation: messagingStyle,
      actions: const [
        AndroidNotificationAction(
          'reply_message',
          'Reply',
          allowGeneratedReplies: true,
          showsUserInterface: false,
          cancelNotification: false,
          inputs: [
            AndroidNotificationActionInput(
              label: 'Reply via Tap Send...',
            ),
          ],
        ),
        AndroidNotificationAction(
          'mark_read',
          'Mark Read',
          showsUserInterface: false,
          cancelNotification: true,
        ),
      ],
    );

    const darwinDetails = DarwinNotificationDetails(
      presentAlert: true,
      presentBadge: true,
      presentSound: true,
      subtitle: 'Tap Send Direct Message',
    );

    final details = NotificationDetails(
      android: androidDetails,
      iOS: darwinDetails,
      macOS: darwinDetails,
      windows: const WindowsNotificationDetails(),
      linux: const LinuxNotificationDetails(),
    );

    final notificationId = _slotId(senderId, base: 10000, span: 20000);
    _prunePeerCaches();
    _peerNotificationIds.putIfAbsent(senderId, () => {}).add(notificationId);
    final payload = jsonEncode({'kind': 'peer', 'peerId': senderId});

    if (_isWindows) {
      await _showWindowsToast(
        id: notificationId,
        title: '$senderName · $transportLabel',
        body: content,
        payload: payload,
      );
      return;
    }

    try {
      await _notificationsPlugin.show(
        id: notificationId,
        title: '$senderName · $transportLabel',
        body: content,
        notificationDetails: details,
        payload: payload,
      );
    } catch (e) {
      debugPrint('Error showing message notification: $e');
    }
  }

  void resetTransferNotificationState(String messageId) {
    _finishedTransfers.remove(messageId);
    _lastProgressEmitMs.remove(messageId);
    _lastProgressPercent.remove(messageId);
    _lastProgressLabel.remove(messageId);
    _transferProgressTokens[messageId] =
        (_transferProgressTokens[messageId] ?? 0) + 1;
  }

  void markTransferFinished(String messageId) {
    _finishedTransfers.add(messageId);
    _lastProgressEmitMs.remove(messageId);
    _lastProgressPercent.remove(messageId);
    _lastProgressLabel.remove(messageId);
    _transferProgressTokens[messageId] =
        (_transferProgressTokens[messageId] ?? 0) + 1;
    if (_finishedTransfers.length > 200) {
      _finishedTransfers.remove(_finishedTransfers.first);
    }
  }

  Future<void> showFileTransferProgressNotification({
    required String messageId,
    required String title,
    required String fileName,
    required double progress,
    String speedStr = '',
    String timeRemaining = '',
    bool isUpload = true,
  }) async {
    if (_finishedTransfers.contains(messageId)) return;
    final safeProgress = progress.isFinite ? progress : 0.0;
    final progressInt = (safeProgress * 100).clamp(0, 100).toInt();
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final lastMs = _lastProgressEmitMs[messageId] ?? 0;
    final lastPct = _lastProgressPercent[messageId] ?? -10;
    final lastLabel = _lastProgressLabel[messageId] ?? '';
    final isQueuedNow = speedStr.toLowerCase().contains('queued');
    final isPriorityNow = speedStr.toLowerCase().contains('priority') && !isQueuedNow;
    final wasQueued = lastLabel.toLowerCase().contains('queued');
    final wasPriority = lastLabel.toLowerCase().contains('priority') && !wasQueued;
    final modeChanged = isQueuedNow != wasQueued || isPriorityNow != wasPriority;
    final elapsedMs = nowMs - lastMs;
    // Throttle Android notification Binder IPC so minor 0.1 MB/s jitter never bypasses rate-limiting.
    if (progressInt < 100 &&
        lastPct >= 0 &&
        !modeChanged &&
        elapsedMs < 450 &&
        (elapsedMs < 200 || (progressInt - lastPct).abs() < 3)) {
      return;
    }
    _lastProgressEmitMs[messageId] = nowMs;
    _lastProgressPercent[messageId] = progressInt;
    _lastProgressLabel[messageId] = speedStr;
    final token = _transferProgressTokens[messageId] ?? 0;

    await init();
    if (_finishedTransfers.contains(messageId) ||
        (_transferProgressTokens[messageId] ?? 0) != token) {
      return;
    }
    final notificationId = _slotId(messageId, base: 30000, span: 30000);
    if (_isWindows) {
      // Avoid repeated audible toast chimes on Windows during chunked progress updates;
      // the completed file toast fires with full sound & click-to-open.
      return;
    }

    final isQueued = speedStr.toLowerCase().contains('queued');
    final isPriority = speedStr.toLowerCase().contains('priority') && !isQueued;
    final statusSubText = isQueued
        ? 'Queued · Priority active'
        : (isPriority
            ? 'Priority First'
            : (isUpload ? 'Sending' : 'Receiving'));
    final List<String> parts = [
      '$progressInt% complete',
      if (speedStr.isNotEmpty) speedStr,
      if (timeRemaining.isNotEmpty) timeRemaining,
    ];
    final bodyText = '$fileName\n${parts.join(' • ')}';

    final androidDetails = AndroidNotificationDetails(
      _fileProgressChannelId,
      _fileProgressChannelName,
      channelDescription: 'Live file transfer progress bars',
      importance: Importance.low,
      priority: Priority.low,
      showProgress: true,
      maxProgress: 100,
      progress: progressInt,
      ongoing: true,
      onlyAlertOnce: true,
      subText: statusSubText,
      icon: '@drawable/ic_notification',
      largeIcon: const DrawableResourceAndroidBitmap('@drawable/ic_notification_large'),
      color: const Color(0xFF2D7A5E),
      category: AndroidNotificationCategory.progress,
      styleInformation: BigTextStyleInformation(
        bodyText,
        contentTitle: title,
        summaryText: parts.join(' • '),
      ),
      actions: const [
        AndroidNotificationAction(
          'cancel_transfer',
          'Cancel',
          showsUserInterface: true,
          cancelNotification: true,
        ),
      ],
    );

    const darwinDetails = DarwinNotificationDetails(
      presentAlert: false,
      presentBadge: false,
      presentSound: false,
    );

    final details = NotificationDetails(
      android: androidDetails,
      iOS: darwinDetails,
      macOS: darwinDetails,
      windows: const WindowsNotificationDetails(),
      linux: const LinuxNotificationDetails(),
    );

    if (_finishedTransfers.contains(messageId) ||
        (_transferProgressTokens[messageId] ?? 0) != token) {
      return;
    }
    try {
      await _notificationsPlugin.show(
        id: notificationId,
        title: title,
        body: '$fileName · ${parts.join(' · ')}',
        notificationDetails: details,
        payload: 'transfer:$messageId',
      );
    } catch (e) {
      debugPrint('Error showing file progress notification: $e');
    }
  }

  Future<void> cancelFileTransferNotification(String messageId) async {
    markTransferFinished(messageId);
    final notificationId = _slotId(messageId, base: 30000, span: 30000);
    if (_isWindows) {
      await _cancelWindowsToast(notificationId);
      return;
    }
    try {
      await _notificationsPlugin.cancel(id: notificationId);
    } catch (_) {}
  }

  Future<void> showFileRequestNotification({
    required String messageId,
    required String senderName,
    required String fileName,
    required int fileSize,
  }) async {
    await init();
    final sizeStr = fileSize > 0 ? ChatMessage.formatBytes(fileSize) : 'Unknown size';
    final detailText =
        '$senderName wants to send "$fileName" ($sizeStr).\nDirect P2P over LAN · 30-min partial resume enabled.';

    final androidDetails = AndroidNotificationDetails(
      _fileChannelId,
      _fileChannelName,
      channelDescription: 'Incoming file transfer requests',
      importance: Importance.max,
      priority: Priority.max,
      showWhen: true,
      subText: 'File Request',
      icon: '@drawable/ic_notification',
      largeIcon: const DrawableResourceAndroidBitmap('@drawable/ic_notification_large'),
      color: const Color(0xFF3E8FB8),
      category: AndroidNotificationCategory.message,
      styleInformation: BigTextStyleInformation(
        detailText,
        contentTitle: 'Incoming File Request from $senderName',
        summaryText: '$fileName · $sizeStr',
      ),
      actions: const [
        AndroidNotificationAction(
          'accept_file',
          'Accept',
          showsUserInterface: true,
          cancelNotification: true,
        ),
        AndroidNotificationAction(
          'decline_file',
          'Decline',
          showsUserInterface: false,
          cancelNotification: true,
        ),
      ],
    );

    const darwinDetails = DarwinNotificationDetails(
      presentAlert: true,
      presentBadge: true,
      presentSound: true,
      subtitle: 'Incoming File Request',
    );

    final details = NotificationDetails(
      android: androidDetails,
      iOS: darwinDetails,
      macOS: darwinDetails,
      windows: const WindowsNotificationDetails(),
      linux: const LinuxNotificationDetails(),
    );

    final notificationId = _slotId(messageId, base: 60000, span: 29000);
    if (_isWindows) {
      await _showWindowsToast(
        id: notificationId,
        title: 'Incoming File from $senderName',
        body: '$fileName ($sizeStr)',
        payload: 'file_request:$messageId',
      );
      return;
    }
    try {
      await _notificationsPlugin.show(
        id: notificationId,
        title: 'Incoming File from $senderName',
        body: '$fileName ($sizeStr)',
        notificationDetails: details,
        payload: 'file_request:$messageId',
      );
    } catch (e) {
      debugPrint('Error showing file request notification: $e');
    }
  }

  Future<void> cancelFileRequestNotification(String messageId) async {
    final notificationId = _slotId(messageId, base: 60000, span: 29000);
    if (_isWindows) {
      await _cancelWindowsToast(notificationId);
      return;
    }
    try {
      await _notificationsPlugin.cancel(id: notificationId);
    } catch (_) {}
  }

  Future<void> showFileNotification({
    required String messageId,
    required String senderName,
    required String fileName,
    required String fileSizeStr,
    required String filePath,
    String? senderId,
    bool showInAppBanner = true,
    bool showSystemNotification = true,
  }) async {
    markTransferFinished(messageId);
    await init();
    if (showInAppBanner &&
        !ActiveChatTracker.isChatOpenWith(senderId, assumeForeground: true)) {
      LiquidGlassPushController.instance.show(
        InAppPushNotice(
          id: 'file_$messageId',
          kind: PushNoticeKind.fileReceived,
          title: 'Received from $senderName',
          peerId: senderId,
          subtitle: '$fileName · $fileSizeStr',
          body: 'Saved securely to Downloads/Tap Send',
          transportLabel: 'Wi-Fi',
          accentColor: LiquidGlassTheme.systemGreen,
          primaryActionLabel: 'Open File',
          secondaryActionLabel: senderId != null ? 'View Chat' : null,
          onTap: () => _openLocalFileOrWarn(filePath, fallbackPeerId: senderId),
          onPrimaryAction: () => _openLocalFileOrWarn(filePath),
          onSecondaryAction: senderId != null
              ? () => onNotificationChatTap?.call(senderId)
              : null,
        ),
      );
    }

    if (!showSystemNotification) return;

    final detailText =
        'File: $fileName\nSize: $fileSizeStr\nSaved to Downloads/Tap Send';

    final androidDetails = AndroidNotificationDetails(
      _fileChannelId,
      _fileChannelName,
      channelDescription: 'Received files',
      importance: Importance.high,
      priority: Priority.high,
      showWhen: true,
      subText: 'Transfer Complete',
      icon: '@drawable/ic_notification',
      largeIcon: const DrawableResourceAndroidBitmap('@drawable/ic_notification_large'),
      color: const Color(0xFF2D7A5E),
      category: AndroidNotificationCategory.status,
      styleInformation: BigTextStyleInformation(
        detailText,
        contentTitle: 'File Received from $senderName',
        summaryText: '$fileName · $fileSizeStr',
      ),
      actions: [
        const AndroidNotificationAction(
          'open_file',
          'Open File',
          showsUserInterface: true,
          cancelNotification: true,
        ),
        if (senderId != null)
          const AndroidNotificationAction(
            'open_chat',
            'Open Chat',
            showsUserInterface: true,
            cancelNotification: true,
          ),
      ],
    );

    const darwinDetails = DarwinNotificationDetails(
      presentAlert: true,
      presentBadge: true,
      presentSound: true,
      subtitle: 'Transfer Complete',
    );

    final details = NotificationDetails(
      android: androidDetails,
      iOS: darwinDetails,
      macOS: darwinDetails,
      windows: const WindowsNotificationDetails(),
      linux: const LinuxNotificationDetails(),
    );

    final notificationId = _slotId(messageId, base: 30000, span: 30000);
    if (senderId != null) {
      _prunePeerCaches();
      _peerNotificationIds.putIfAbsent(senderId, () => {}).add(notificationId);
    }

    final payload = jsonEncode({
      'kind': 'file',
      'path': filePath,
      'peerId': ?senderId,
    });

    if (_isWindows) {
      await _showWindowsToast(
        id: notificationId,
        title: 'File Received from $senderName',
        body: '$fileName ($fileSizeStr)',
        payload: payload,
      );
      return;
    }

    try {
      await _notificationsPlugin.show(
        id: notificationId,
        title: 'File Received from $senderName',
        body: '$fileName ($fileSizeStr)',
        notificationDetails: details,
        payload: payload,
      );
    } catch (e) {
      debugPrint('Error showing file notification: $e');
    }
  }

  Future<void> cancelPeerNotifications(String peerId) async {
    _peerMessageHistory.remove(peerId);
    LiquidGlassPushController.instance.dismissForPeer(peerId);
    final fixedPeerSlot = _slotId(peerId, base: 10000, span: 20000);
    if (_isWindows) {
      await _cancelWindowsToast(fixedPeerSlot);
      final ids = _peerNotificationIds.remove(peerId);
      if (ids != null) {
        for (final id in ids) {
          await _cancelWindowsToast(id);
        }
      }
      return;
    }
    try {
      await _notificationsPlugin.cancel(id: fixedPeerSlot);
    } catch (_) {}

    final ids = _peerNotificationIds.remove(peerId);
    if (ids != null) {
      for (final id in ids) {
        try {
          await _notificationsPlugin.cancel(id: id);
        } catch (_) {}
      }
    }
  }

  Future<void> showCallNotification({
    required String callerName,
    bool isVideo = false,
    bool isAutoAnswered = false,
  }) async {
    await init();
    final callKindLabel = isVideo ? 'HD Video Call' : 'Voice Call';
    final androidDetails = AndroidNotificationDetails(
      _callChannelId,
      _callChannelName,
      channelDescription: 'Incoming P2P calls',
      importance: Importance.max,
      priority: Priority.max,
      fullScreenIntent: true,
      subText: callKindLabel,
      icon: '@drawable/ic_notification',
      largeIcon: const DrawableResourceAndroidBitmap('@drawable/ic_notification_large'),
      color: const Color(0xFF2D7A5E),
      category: AndroidNotificationCategory.call,
      ongoing: !isAutoAnswered,
      autoCancel: isAutoAnswered,
      playSound: true,
      enableVibration: true,
      styleInformation: BigTextStyleInformation(
        isAutoAnswered
            ? 'Connected with $callerName (Intercom Mode)'
            : '$callerName is calling on Direct LAN ($callKindLabel)',
        contentTitle: isAutoAnswered ? 'Call Auto-Answered' : 'Incoming $callKindLabel',
        summaryText: 'Tap Send P2P',
      ),
      actions: isAutoAnswered
          ? const []
          : const [
              AndroidNotificationAction(
                'accept_call',
                'Answer',
                showsUserInterface: true,
                cancelNotification: true,
              ),
              AndroidNotificationAction(
                'decline_call',
                'Decline',
                showsUserInterface: false,
                cancelNotification: true,
              ),
            ],
    );

    const darwinDetails = DarwinNotificationDetails(
      presentAlert: true,
      presentBadge: true,
      presentSound: true,
      subtitle: 'Tap Send Incoming Call',
    );

    final details = NotificationDetails(
      android: androidDetails,
      iOS: darwinDetails,
      macOS: darwinDetails,
      windows: const WindowsNotificationDetails(
        scenario: WindowsNotificationScenario.incomingCall,
      ),
      linux: const LinuxNotificationDetails(
        urgency: LinuxNotificationUrgency.critical,
      ),
    );

    const notificationId = 99999;

    if (_isWindows) {
      await _showWindowsToast(
        id: notificationId,
        title: isAutoAnswered ? 'Call Auto-Answered' : 'Incoming $callKindLabel',
        body: isAutoAnswered
            ? 'Connected with $callerName (Intercom Mode)'
            : '$callerName is calling on local Wi-Fi...',
        payload: 'call:$callerName',
        scenario: isAutoAnswered ? 'default' : 'incomingCall',
      );
      return;
    }

    try {
      await _notificationsPlugin.show(
        id: notificationId,
        title: isAutoAnswered ? 'Call Auto-Answered' : 'Incoming $callKindLabel',
        body: isAutoAnswered
            ? 'Connected with $callerName (Intercom Mode)'
            : '$callerName is calling on local Wi-Fi...',
        notificationDetails: details,
        payload: 'call:$callerName',
      );
    } catch (e) {
      debugPrint('Error showing call notification: $e');
    }
  }

  Future<void> cancelCallNotification() async {
    if (_isWindows) {
      await _cancelWindowsToast(99999);
      return;
    }
    try {
      await _notificationsPlugin.cancel(id: 99999);
    } catch (_) {}
    await NativeAudioService.cancelWakeCallNotifications();
  }
}
