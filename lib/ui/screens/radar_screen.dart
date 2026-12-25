import 'dart:async';
import 'dart:io';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../../models/chat_message.dart';
import '../../models/peer_device.dart';
import '../../services/active_chat_tracker.dart';
import '../../services/call_service.dart';
import '../../services/hybrid_ble_service.dart';
import '../../services/local_server.dart';
import '../../services/network_service.dart';
import '../../services/storage_service.dart';
import '../../services/transfer_service.dart';
import '../../theme/liquid_glass_surface.dart';
import '../../theme/liquid_glass_theme.dart';
import '../../theme/responsive_layout.dart';
import '../../theme/rubber_elastic.dart';
import '../widgets/liquid_glass_context_menu.dart';
import '../widgets/liquid_glass_toast_overlay.dart';
import '../widgets/radar_pulse.dart';
import 'call_screen.dart';
import 'chat_screen.dart';

class RadarScreen extends StatefulWidget {
  final NetworkService networkService;
  final StorageService storageService;
  final TransferService transferService;
  final CallService callService;
  final HybridBleService? bleService;
  final LocalServer? localServer;
  final Stream<ChatMessage>? incomingMessageStream;
  final Stream<ChatMessage>? incomingFileStream;
  final Stream<dynamic>? incomingReceiptStream;
  final Stream<Map<String, String>>? incomingDeleteStream;
  final Stream<Map<String, dynamic>>? incomingFileProgressStream;
  final Stream<dynamic>? incomingFileCancelStream;
  final Stream<Map<String, dynamic>>? incomingTypingStream;
  final bool embedInScaffold;
  final bool isActive;

  const RadarScreen({
    super.key,
    required this.networkService,
    required this.storageService,
    required this.transferService,
    required this.callService,
    this.bleService,
    this.localServer,
    this.incomingMessageStream,
    this.incomingFileStream,
    this.incomingReceiptStream,
    this.incomingDeleteStream,
    this.incomingFileProgressStream,
    this.incomingFileCancelStream,
    this.incomingTypingStream,
    this.embedInScaffold = true,
    this.isActive = true,
  });

  @override
  State<RadarScreen> createState() => _RadarScreenState();
}

class _RadarScreenState extends State<RadarScreen>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  late AnimationController _spinController;
  late Listenable _radarListenable;
  Timer? _tabEnterScanTimer;
  bool _isScanning = false;

  Listenable _buildRadarListenable() => widget.bleService == null
      ? widget.networkService
      : Listenable.merge([widget.networkService, widget.bleService!]);

  @override
  void initState() {
    super.initState();
    _radarListenable = _buildRadarListenable();
    WidgetsBinding.instance.addObserver(this);
    _spinController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 900),
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      void startScan({int delayMs = 0}) {
        if (!mounted) return;
        widget.networkService.setRadarRealtimeActive(
          widget.isActive,
          owner: widget.embedInScaffold ? 'radar_tab' : 'radar_screen',
        );
        if (!widget.isActive) return;
        if (delayMs > 0) {
          _tabEnterScanTimer?.cancel();
          _tabEnterScanTimer = Timer(Duration(milliseconds: delayMs), () {
            if (!mounted || !widget.isActive) return;
            _triggerScan(force: false, playHaptic: false);
          });
        } else {
          _triggerScan(force: false, playHaptic: false);
        }
      }

      final anim = ModalRoute.of(context)?.animation;
      if (!widget.embedInScaffold || anim == null || anim.isCompleted) {
        startScan(delayMs: widget.embedInScaffold ? 90 : 240);
        return;
      }
      void listener(AnimationStatus status) {
        if (status == AnimationStatus.completed || status == AnimationStatus.dismissed) {
          anim.removeStatusListener(listener);
          if (status == AnimationStatus.completed) {
            startScan(delayMs: 90);
          }
        }
      }
      anim.addStatusListener(listener);
    });
  }

  @override
  void didUpdateWidget(RadarScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.networkService != widget.networkService ||
        oldWidget.bleService != widget.bleService) {
      _radarListenable = _buildRadarListenable();
    }
    if (oldWidget.isActive != widget.isActive) {
      _tabEnterScanTimer?.cancel();
      widget.networkService.setRadarRealtimeActive(
        widget.isActive,
        owner: widget.embedInScaffold ? 'radar_tab' : 'radar_screen',
      );
      if (widget.isActive) {
        _tabEnterScanTimer = Timer(const Duration(milliseconds: 240), () {
          if (!mounted || !widget.isActive) return;
          _triggerScan(force: false, playHaptic: false);
        });
      }
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (!mounted) return;
    final owner = widget.embedInScaffold ? 'radar_tab' : 'radar_screen';
    if (state == AppLifecycleState.resumed && widget.isActive) {
      widget.networkService.setRadarRealtimeActive(true, owner: owner);
      _triggerScan(force: false, playHaptic: false);
    } else if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.detached) {
      widget.networkService.setRadarRealtimeActive(false, owner: owner);
    }
  }

  @override
  void dispose() {
    _tabEnterScanTimer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    widget.networkService.setRadarRealtimeActive(
      false,
      owner: widget.embedInScaffold ? 'radar_tab' : 'radar_screen',
    );
    _spinController.dispose();
    super.dispose();
  }

  int _scanGeneration = 0;

  Future<void> _triggerScan({bool force = false, bool playHaptic = true}) async {
    if (_isScanning && !playHaptic) return;
    if (playHaptic) {
      HapticFeedback.lightImpact();
    }
    final gen = ++_scanGeneration;
    final sw = Stopwatch()..start();

    if (!_isScanning) {
      setState(() => _isScanning = true);
    }
    if (!_spinController.isAnimating) {
      _spinController.repeat();
    }

    widget.networkService.broadcastNow();
    try {
      if (widget.storageService.settings.isBluetoothHybridEnabled) {
        await widget.bleService?.broadcastAnnouncement(
          localIp: widget.networkService.myLocalIp,
        );
      }
      await widget.networkService.scanSubnetForWifiDevices(force: force);

      // Guarantee at least one visible full 900ms rotation even when scan returns early/cached
      final remainingMs = 900 - sw.elapsedMilliseconds;
      if (remainingMs > 0) {
        await Future.delayed(Duration(milliseconds: remainingMs));
      }
      if (!mounted || gen != _scanGeneration) return;

      // Smoothly complete the current revolution instead of snapping abruptly back to 0
      if (_spinController.value > 0.02 && _spinController.value < 0.98) {
        final tailMs = ((1.0 - _spinController.value) * 650).round().clamp(120, 650);
        await _spinController.animateTo(
          1.0,
          duration: Duration(milliseconds: tailMs),
          curve: Curves.easeOutCubic,
        );
      }
    } catch (_) {
    } finally {
      if (mounted && gen == _scanGeneration) {
        _spinController.stop();
        _spinController.value = 0.0;
        setState(() => _isScanning = false);
      }
    }
  }

  void _openChat(PeerDevice peer) {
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
          incomingMessageStream: widget.incomingMessageStream,
          incomingFileStream: widget.incomingFileStream,
          incomingReceiptStream: widget.incomingReceiptStream,
          incomingDeleteStream: widget.incomingDeleteStream,
          incomingFileProgressStream: widget.incomingFileProgressStream,
          incomingFileCancelStream: widget.incomingFileCancelStream,
          incomingTypingStream: widget.incomingTypingStream,
        ),
      ),
    ).then((_) {
      if (ActiveChatTracker.activePeerId == peer.id) {
        ActiveChatTracker.activePeerId = null;
      }
    });
  }

  Future<void> _quickSendFile(PeerDevice peer) async {
    if (peer.ip.isEmpty) {
      if (mounted) {
        LiquidGlassToastController.instance.showInfo(
          'Wi-Fi Required',
          subtitle: 'Connect both devices to the same Wi-Fi LAN',
        );
      }
      return;
    }
    try {
      final platformFile = await FilePicker.pickFile(type: FileType.any);
      if (platformFile == null || platformFile.path == null) return;

      final file = File(platformFile.path!);
      final fileName = platformFile.name;
      await widget.storageService.unhideChatPeer(peer.id);

      if (!mounted) return;
      LiquidGlassToastController.instance.showInfo(
        'Sending $fileName',
        subtitle: 'Delivering to ${peer.name}',
      );

      final sent = await widget.transferService.sendFile(
        peer: peer,
        file: file,
        originalFileName: fileName,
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

      if (!mounted) return;
      if (sent.status == MessageStatus.delivered) {
        LiquidGlassToastController.instance.showSuccess(
          'Sent to ${peer.name}',
          subtitle: fileName,
        );
      } else if (sent.status == MessageStatus.cancelled) {
        LiquidGlassToastController.instance.showInfo(
          'Transfer Cancelled',
          subtitle: sent.cancelReason ?? fileName,
        );
      } else {
        LiquidGlassToastController.instance.showError(
          'Transfer Failed',
          subtitle: sent.cancelReason ?? 'Could not deliver $fileName',
        );
      }
    } catch (e) {
      if (mounted) {
        LiquidGlassToastController.instance.showError(
          'Transfer Failed',
          subtitle: '$e',
        );
      }
    }
  }

  void _startCall(PeerDevice peer, {required bool isVideo}) {
    widget.callService.initiateCall(peer, isVideo: isVideo);
    Navigator.push(
      context,
      LiquidGlassPageRoute(
        settings: const RouteSettings(name: '/call'),
        builder: (_) => CallScreen(callService: widget.callService, peer: peer),
      ),
    );
  }

  void _copyIpToClipboard(String ip) {
    if (ip.isEmpty) return;
    Clipboard.setData(ClipboardData(text: ip));
    if (mounted) {
      LiquidGlassToastController.instance.showSuccess(
        'Copied IP Address',
        subtitle: ip,
      );
    }
  }

  void _showThisDeviceOptions({
    required String deviceName,
    required IconData icon,
    required String myIp,
    required bool isWifiConnected,
    required bool bleActive,
    Rect? anchorRect,
  }) {
    final statusSub = isWifiConnected && myIp.isNotEmpty
        ? 'Connected to Wi-Fi · $myIp${bleActive ? ' · BLE Mesh' : ''}'
        : (bleActive ? 'Bluetooth Mesh Active' : 'Wi-Fi Offline');
    final accent = isWifiConnected
        ? LiquidGlassTheme.systemGreen
        : (bleActive ? LiquidGlassTheme.systemCyan : LiquidGlassTheme.primary);

    showLiquidGlassContextMenu<void>(
      context: context,
      anchorRect: anchorRect,
      accentColor: accent,
      previewBuilder: buildLiquidGlassDevicePreview(
        icon: icon,
        name: deviceName,
        subtitle: statusSub,
        badgeColor: accent,
        badgeLabel: 'This Device',
      ),
      title: deviceName,
      subtitle: 'Your local device appears in the list only and never duplicates on the radar.',
      actions: [
        if (isWifiConnected && myIp.isNotEmpty)
          LiquidGlassContextAction(
            label: 'Copy Local IP',
            subtitle: myIp,
            icon: CupertinoIcons.doc_on_doc,
            onTap: () => _copyIpToClipboard(myIp),
          ),
        LiquidGlassContextAction(
          label: 'Rescan Network & Mesh',
          subtitle: 'Broadcast presence & probe nearby devices',
          icon: CupertinoIcons.arrow_clockwise,
          onTap: () => _triggerScan(force: true),
        ),
      ],
      cancelLabel: 'Close',
    );
  }

  void _showPeerRadarOptions(PeerDevice peer, {Rect? anchorRect}) {
    final wifiReachable = widget.networkService.isPeerReachableOnWifi(peer);
    final canReachOrWake = peer.isWifiOnline ||
        wifiReachable ||
        peer.ip.isNotEmpty ||
        peer.isBleOnline;
    final accent = peer.isWifiOnline
        ? LiquidGlassTheme.systemGreen
        : (peer.isBleOnline
            ? LiquidGlassTheme.systemCyan
            : LiquidGlassTheme.systemOrange);
    final subLabel = peer.isWifiOnline
        ? '${peer.ip}${peer.isBleOnline ? ' · Hybrid BLE' : ''}'
        : (wifiReachable
            ? '${peer.ip} · App closed (Wake Push)'
            : (peer.rssi != null ? 'Bluetooth Mesh · ${peer.rssi} dBm' : 'Bluetooth Mesh'));
    final badgeLabel = peer.isOnline
        ? peer.transportLabel
        : (wifiReachable ? 'Standby' : 'Bluetooth');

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
          ? 'Ready on Wi-Fi LAN · Choose a direct action.'
          : (wifiReachable
              ? 'On same Wi-Fi (app closed) · Messages & calls wake via push.'
              : 'Available via Bluetooth LE Mesh for instant text chat.'),
      actions: [
        LiquidGlassContextAction(
          label: 'Open Chat',
          subtitle: peer.isWifiOnline
              ? 'Message & view shared files'
              : 'Send message (queues & wakes peer)',
          icon: CupertinoIcons.chat_bubble_fill,
          onTap: () => _openChat(peer),
        ),
        if (canReachOrWake && (peer.isWifiOnline || wifiReachable || peer.ip.isNotEmpty)) ...[
          LiquidGlassContextAction(
            label: 'Send File',
            subtitle: peer.isWifiOnline
                ? 'High-speed direct LAN transfer'
                : 'Queue file & wake peer via push',
            icon: CupertinoIcons.paperclip,
            onTap: () => _quickSendFile(peer),
          ),
          LiquidGlassContextAction(
            label: 'Voice Call',
            subtitle: peer.isWifiOnline
                ? 'Direct P2P intercom audio'
                : 'Ring peer & send call push notification',
            icon: CupertinoIcons.phone_fill,
            onTap: () => _startCall(peer, isVideo: false),
          ),
          LiquidGlassContextAction(
            label: 'Video Call',
            subtitle: peer.isWifiOnline
                ? 'Direct P2P HD video call'
                : 'Ring peer & send video call push notification',
            icon: CupertinoIcons.videocam_fill,
            onTap: () => _startCall(peer, isVideo: true),
          ),
        ],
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
            onTap: () => _copyIpToClipboard(peer.ip),
          ),
      ],
      cancelLabel: 'Cancel',
    );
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
      onProbeAgain: () => _triggerScan(force: true),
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
      placeholder: 'Enter device name',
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

  @override
  Widget build(BuildContext context) {
    final isDark = LiquidGlassTheme.isDark(context);
    final ink = LiquidGlassTheme.ink(context);
    final inkMuted = LiquidGlassTheme.inkMuted(context);
    final accentInk = LiquidGlassTheme.accentInk(context);
    final hPad = ResponsiveLayout.horizontalPadding(context);
    final glass = widget.storageService.settings.glassStrength;

    final body = AnimatedBuilder(
      animation: _radarListenable,
      builder: (context, _) {
        final isWifiConnected = widget.networkService.isWifiConnected;
        final hybridEnabled = widget.storageService.settings.isBluetoothHybridEnabled;
        final bleActive = hybridEnabled && (widget.bleService?.isRunning == true);
        final onlineNowPeers = widget.networkService.onlinePeers
            .where((d) => !widget.networkService.isSelfDevice(d))
            .toList();
        final standbyAppPeers = widget.networkService.peers
            .where((p) =>
                !widget.networkService.isSelfDevice(p) &&
                !widget.networkService.isPeerReachableNow(p) &&
                widget.networkService.isPeerReachableOnWifi(p) &&
                !onlineNowPeers.any((o) => o.id == p.id))
            .toList();
        // Keep closed-app Tap Send peers in TAP SEND PEERS so Chat/File/Voice/Video options remain available!
        final peers = <PeerDevice>[...onlineNowPeers, ...standbyAppPeers];
        final myIp = widget.networkService.myLocalIp ?? '';
        final gwIp = widget.networkService.gatewayIp;
        final allNonApp = widget.networkService.nonAppDevices;
        final nonAppClients = allNonApp
            .where((d) =>
                !widget.networkService.isSelfDevice(d) &&
                !NetworkService.isRouterOrGatewayDevice(
                  d,
                  myLocalIp: myIp,
                  gatewayIp: gwIp,
                ) &&
                !peers.any((p) =>
                    p.ip == d.ip ||
                    (p.mac != null &&
                        d.mac != null &&
                        p.mac!.isNotEmpty &&
                        p.mac!.toLowerCase() == d.mac!.toLowerCase())))
            .toList();
        final connectedClients = nonAppClients;
        final gatewayRouters = allNonApp
            .where((d) =>
                !widget.networkService.isSelfDevice(d) &&
                NetworkService.isRouterOrGatewayDevice(
                  d,
                  myLocalIp: myIp,
                  gatewayIp: gwIp,
                ))
            .toList();
        final totalConnected = peers.length + connectedClients.length;
        final selfName = widget.storageService.settings.deviceName;
        final selfIcon = (Platform.isWindows || Platform.isMacOS || Platform.isLinux)
            ? CupertinoIcons.desktopcomputer
            : (ResponsiveLayout.formFactorOf(context) != AppFormFactor.phone
                ? Icons.tablet_mac_rounded
                : CupertinoIcons.device_phone_portrait);

        if (!isWifiConnected && !hybridEnabled && peers.isEmpty) {
          return Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(24.0),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 420),
                child: LiquidGlassSurface(
                  borderRadius: 28,
                  glassStrength: glass,
                  liveBlur: false,
                  accentWetColor: LiquidGlassTheme.systemRed,
                  padding: const EdgeInsets.all(24),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(CupertinoIcons.wifi_slash, size: 54, color: LiquidGlassTheme.systemRed),
                      const SizedBox(height: 16),
                      Text(
                        'Wi-Fi Disconnected',
                        style: TextStyle(fontSize: 20, fontWeight: FontWeight.w800, color: ink),
                      ),
                      const SizedBox(height: 8),
                      Text(
                        'Connect to Wi-Fi or turn on Hybrid Bluetooth Mesh in Settings to discover nearby devices.',
                        textAlign: TextAlign.center,
                        style: TextStyle(fontSize: 13.5, color: inkMuted, height: 1.4),
                      ),
                      const SizedBox(height: 18),
                      LiquidGlassProminentButton(
                        onTap: () => _triggerScan(force: true),
                        child: const Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(CupertinoIcons.arrow_clockwise, size: 16, color: LiquidGlassTheme.mintMist),
                            SizedBox(width: 8),
                            Text('Retry Scan', style: TextStyle(color: LiquidGlassTheme.mintMist, fontWeight: FontWeight.w700)),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          );
        }

        return Center(
          child: ConstrainedBox(
            constraints: BoxConstraints(maxWidth: ResponsiveLayout.contentMaxWidth(context)),
            child: ListView(
              physics: GlassLockableScrollPhysics.platform(bouncingOnIos: Platform.isIOS),
              padding: EdgeInsets.fromLTRB(
                hPad,
                12,
                hPad,
                widget.embedInScaffold ? 28 : 112,
              ),
              children: [
                // Hero Radar Pulse Card
                LiquidGlassSurface(
                  borderRadius: 28,
                  glassStrength: glass,
                  liveBlur: false,
                  accentWetColor: LiquidGlassTheme.systemGreen,
                  padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 20),
                  child: Column(
                    children: [
                      Builder(
                        builder: (radarCtx) => LayoutBuilder(
                          builder: (context, radarBox) {
                            final scopeSize =
                                (radarBox.maxWidth - 12).clamp(220.0, 304.0);
                            final radarDevices = <PeerDevice>[
                              ...peers,
                              ...connectedClients,
                            ]
                                .where((d) => !widget.networkService.isSelfDevice(d))
                                .toList();
                            return RadarPulseAnimation(
                              size: scopeSize,
                              centerRadius: 22,
                              showSweepBeam: true,
                              devices: radarDevices,
                              onDeviceTapWithRect: (device, nodeRect) {
                                if (widget.networkService.isSelfDevice(device)) {
                                  return;
                                }
                                final rect = nodeRect ?? anchorRectOf(radarCtx);
                                if (device.hasApp) {
                                  _showPeerRadarOptions(device, anchorRect: rect);
                                } else {
                                  _showNonAppDeviceInfo(device, anchorRect: rect);
                                }
                              },
                            );
                          },
                        ),
                      ),
                      const SizedBox(height: 14),
                      Text(
                        widget.storageService.settings.deviceName,
                        style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800, color: ink),
                      ),
                      const SizedBox(height: 6),
                      Wrap(
                        spacing: 8,
                        runSpacing: 6,
                        alignment: WrapAlignment.center,
                        children: [
                          _statusBadge(
                            isDark: isDark,
                            icon: CupertinoIcons.device_phone_portrait,
                            label: '$totalConnected Connected ${totalConnected == 1 ? 'Device' : 'Devices'}',
                            color: LiquidGlassTheme.systemGreen,
                          ),
                          _statusBadge(
                            isDark: isDark,
                            icon: CupertinoIcons.wifi,
                            label: isWifiConnected ? 'Connected to Wi-Fi · $myIp' : 'Wi-Fi Offline',
                            color: isWifiConnected ? LiquidGlassTheme.systemGreen : LiquidGlassTheme.systemOrange,
                          ),
                          if (widget.networkService.isRadarRealtimeActive)
                            _statusBadge(
                              isDark: isDark,
                              icon: CupertinoIcons.dot_radiowaves_left_right,
                              label: 'Realtime Scan',
                              color: LiquidGlassTheme.systemGreen,
                            ),
                          if (hybridEnabled)
                            _statusBadge(
                              isDark: isDark,
                              icon: CupertinoIcons.bluetooth,
                              label: bleActive ? 'BLE Mesh Active' : 'BLE Ready',
                              color: LiquidGlassTheme.systemCyan,
                            ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      Text(
                        'Total connected: $totalConnected (${peers.length} Tap Send · ${connectedClients.length} Wi-Fi, excludes router)',
                        textAlign: TextAlign.center,
                        style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600, color: inkMuted),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 18),

                // This Device (shown in radar list only, excluded from orbital radar nodes)
                Text(
                  'THIS DEVICE',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w800,
                    letterSpacing: 0.7,
                    color: inkMuted,
                  ),
                ),
                const SizedBox(height: 10),
                _buildThisDeviceCard(
                  deviceName: selfName,
                  icon: selfIcon,
                  myIp: myIp,
                  isWifiConnected: isWifiConnected,
                  bleActive: bleActive,
                  glass: glass,
                  isDark: isDark,
                  ink: ink,
                  inkMuted: inkMuted,
                ),
                const SizedBox(height: 18),

                // Nearby Tap Send Peers
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        'TAP SEND PEERS (${peers.length})',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w800,
                          letterSpacing: 0.7,
                          color: inkMuted,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    LiquidGlassTapButton(
                      onTap: () => _triggerScan(force: true),
                      height: 34,
                      borderRadius: 17,
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          RotationTransition(
                            turns: _spinController,
                            child: Icon(CupertinoIcons.arrow_clockwise, size: 14, color: accentInk),
                          ),
                          const SizedBox(width: 5),
                          Text(
                            _isScanning ? 'Scanning...' : 'Rescan',
                            style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: accentInk),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 10),

                if (peers.isEmpty)
                  LiquidGlassSurface(
                    borderRadius: 22,
                    glassStrength: glass,
                    liveBlur: false,
                    padding: const EdgeInsets.all(20),
                    child: Text(
                      'Open Tap Send on nearby phones, tablets, or PCs over Wi-Fi or Bluetooth range to appear here.',
                      textAlign: TextAlign.center,
                      style: TextStyle(fontSize: 13.5, color: inkMuted, height: 1.4),
                    ),
                  )
                else
                  ...peers.map((p) => _buildPeerRadarCard(p, glass, isDark, ink, inkMuted)),

                if (connectedClients.isNotEmpty) ...[
                  const SizedBox(height: 20),
                  Text(
                    'CONNECTED WI-FI DEVICES (${connectedClients.length})',
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w800,
                      letterSpacing: 0.7,
                      color: inkMuted,
                    ),
                  ),
                  const SizedBox(height: 10),
                  ...connectedClients.map((d) => _buildNonAppDeviceCard(d, glass, isDark, ink, inkMuted)),
                ],

                if (gatewayRouters.isNotEmpty) ...[
                  const SizedBox(height: 20),
                  Text(
                    'WI-FI ROUTER / GATEWAY (EXCLUDED FROM COUNT)',
                    style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w700,
                      letterSpacing: 0.6,
                      color: inkMuted,
                    ),
                  ),
                  const SizedBox(height: 8),
                  ...gatewayRouters.map((d) => _buildNonAppDeviceCard(d, glass, isDark, ink, inkMuted)),
                ],
              ],
            ),
          ),
        );
      },
    );

    if (!widget.embedInScaffold) {
      return body;
    }

    return Scaffold(
      backgroundColor: isDark ? LiquidGlassTheme.bgDark : LiquidGlassTheme.bgLight,
      body: LiquidGlassBackdropCanvas(
        child: SafeArea(
          bottom: false,
          child: LiquidGlassOverlayColumn(
            children: [
              Padding(
                padding: EdgeInsets.fromLTRB(hPad, 8, hPad, 6),
                child: LiquidGlassSurface(
                    borderRadius: 24,
                    glassStrength: glass,
                    liveBlur: false,
                    fillOpacity: isDark
                        ? (0.46 * glass).clamp(0.18, 0.72)
                        : (0.44 * glass).clamp(0.18, 0.74),
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                    child: Row(
                      children: [
                        LiquidGlassTapButton(
                          onTap: () => Navigator.pop(context),
                          width: 38,
                          height: 38,
                          borderRadius: 19,
                          stretchLimit: 16.0,
                          stretchIntensity: 0.34,
                          semanticLabel: 'Back',
                          child: Transform.translate(
                            offset: const Offset(-1.0, 0.0),
                            child: Icon(CupertinoIcons.chevron_back, size: 19, color: ink),
                          ),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Text(
                            'Radar Scanner',
                            style: TextStyle(fontSize: 18, fontWeight: FontWeight.w800, color: ink),
                          ),
                        ),
                        LiquidGlassTapButton(
                          onTap: () => _triggerScan(force: true),
                          width: 38,
                          height: 38,
                          borderRadius: 19,
                          semanticLabel: 'Rescan',
                          child: RotationTransition(
                            turns: _spinController,
                            child: Icon(CupertinoIcons.arrow_clockwise, size: 17, color: accentInk),
                          ),
                        ),
                      ],
                    ),
                  ),
              ),
              Expanded(child: RepaintBoundary(child: body)),
            ],
          ),
        ),
      ),
    );
  }

  Widget _statusBadge({
    required bool isDark,
    required IconData icon,
    required String label,
    required Color color,
  }) {
    final labelColor =
        isDark ? color : Color.lerp(color, LiquidGlassTheme.obsidianPine, 0.34)!;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: BoxDecoration(
        color: color.withValues(alpha: isDark ? 0.20 : 0.12),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: color.withValues(alpha: isDark ? 0.42 : 0.28)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 12, color: labelColor),
          const SizedBox(width: 5),
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w700, color: labelColor),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildThisDeviceCard({
    required String deviceName,
    required IconData icon,
    required String myIp,
    required bool isWifiConnected,
    required bool bleActive,
    required double glass,
    required bool isDark,
    required Color ink,
    required Color inkMuted,
  }) {
    final accent = isWifiConnected
        ? LiquidGlassTheme.systemGreen
        : (bleActive ? LiquidGlassTheme.systemCyan : LiquidGlassTheme.primary);
    final statusSub = isWifiConnected && myIp.isNotEmpty
        ? 'Connected to Wi-Fi · $myIp${bleActive ? ' · BLE Mesh' : ''}'
        : (bleActive ? 'Bluetooth Mesh Ready' : 'Offline');

    return Builder(
      builder: (tileCtx) => RubberElasticTap(
        pressedScale: 0.96,
        rubberSquashRatio: 0.25,
        stretchLimit: 16.0,
        stretchIntensity: 0.22,
        borderRadius: BorderRadius.circular(22),
        semanticLabel: '$deviceName · This Device',
        onTap: () => _showThisDeviceOptions(
          deviceName: deviceName,
          icon: icon,
          myIp: myIp,
          isWifiConnected: isWifiConnected,
          bleActive: bleActive,
          anchorRect: anchorRectOf(tileCtx),
        ),
        child: LiquidGlassSurface(
          borderRadius: 22,
          glassStrength: glass,
          liveBlur: false,
          accentWetColor: accent,
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 13),
          child: Row(
            children: [
              Container(
                width: 44,
                height: 44,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: accent.withValues(alpha: isDark ? 0.22 : 0.12),
                  shape: BoxShape.circle,
                ),
                child: Icon(icon, color: accent, size: 22),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Flexible(
                          child: Text(
                            deviceName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 15.5,
                              fontWeight: FontWeight.w800,
                              color: ink,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        _statusBadge(
                          isDark: isDark,
                          icon: CupertinoIcons.checkmark_seal_fill,
                          label: 'This Device',
                          color: accent,
                        ),
                      ],
                    ),
                    const SizedBox(height: 3),
                    Text(
                      statusSub,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: inkMuted,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              Icon(CupertinoIcons.chevron_forward, size: 15, color: inkMuted),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildPeerRadarCard(
    PeerDevice peer,
    double glass,
    bool isDark,
    Color ink,
    Color inkMuted,
  ) {
    final wifiReachable = widget.networkService.isPeerReachableOnWifi(peer);
    final canWifiOrStandby = peer.isWifiOnline || wifiReachable || peer.ip.isNotEmpty;
    final accent = peer.isWifiOnline
        ? LiquidGlassTheme.systemGreen
        : (peer.isBleOnline
            ? LiquidGlassTheme.systemCyan
            : LiquidGlassTheme.systemOrange);
    final subLabel = peer.isWifiOnline
        ? '${peer.ip}${peer.isBleOnline ? ' · Hybrid BLE' : ''}'
        : (wifiReachable
            ? '${peer.ip} · App closed (Wake via Push)'
            : (peer.rssi != null ? 'Bluetooth Mesh · ${peer.rssi} dBm' : 'Bluetooth Mesh'));
    final badgeIcon = (peer.isWifiOnline || wifiReachable)
        ? CupertinoIcons.wifi
        : CupertinoIcons.bluetooth;
    final badgeLabel = peer.isOnline
        ? peer.transportLabel
        : (wifiReachable ? 'Standby' : 'Bluetooth');

    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Builder(
        builder: (cardCtx) => LiquidGlassSurface(
          borderRadius: 22,
          glassStrength: glass,
          liveBlur: false,
          accentWetColor: accent,
          padding: EdgeInsets.zero,
          child: Column(
            children: [
              RubberElasticTap(
                pressedScale: 0.96,
                rubberSquashRatio: 0.25,
                stretchLimit: 16.0,
                stretchIntensity: 0.22,
                borderRadius: const BorderRadius.vertical(top: Radius.circular(22)),
                semanticLabel: peer.name,
                onTap: () => _showPeerRadarOptions(
                  peer,
                  anchorRect: anchorRectOf(cardCtx),
                ),
                child: Container(
                  color: Colors.transparent,
                  padding: const EdgeInsets.fromLTRB(14, 14, 14, 10),
                  child: Row(
                    children: [
                      Container(
                        width: 44,
                        height: 44,
                        alignment: Alignment.center,
                        decoration: BoxDecoration(
                          color: accent.withValues(alpha: isDark ? 0.22 : 0.12),
                          shape: BoxShape.circle,
                        ),
                        child: Icon(peer.platformIcon, color: accent, size: 22),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              peer.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontSize: 15.5, fontWeight: FontWeight.w800, color: ink),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              subLabel,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: inkMuted),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 6),
                      _statusBadge(
                        isDark: isDark,
                        icon: badgeIcon,
                        label: badgeLabel,
                        color: accent,
                      ),
                      const SizedBox(width: 6),
                      Icon(CupertinoIcons.chevron_forward, size: 15, color: inkMuted),
                    ],
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(14, 2, 14, 14),
                child: Row(
                  children: [
                    Expanded(
                      child: _buildActionButton(
                        icon: CupertinoIcons.chat_bubble_fill,
                        label: 'Chat',
                        color: LiquidGlassTheme.primary,
                        onTap: () => _openChat(peer),
                      ),
                    ),
                    if (canWifiOrStandby) ...[
                      const SizedBox(width: 8),
                      Expanded(
                        child: _buildActionButton(
                          icon: CupertinoIcons.paperclip,
                          label: 'Send File',
                          color: LiquidGlassTheme.systemGreen,
                          onTap: () => _quickSendFile(peer),
                        ),
                      ),
                      const SizedBox(width: 8),
                      _buildIconAction(
                        icon: CupertinoIcons.phone_fill,
                        color: LiquidGlassTheme.systemBlue,
                        semanticLabel: 'Voice Call',
                        onTap: () => _startCall(peer, isVideo: false),
                      ),
                      const SizedBox(width: 8),
                      _buildIconAction(
                        icon: CupertinoIcons.videocam_fill,
                        color: LiquidGlassTheme.systemViolet,
                        semanticLabel: 'Video Call',
                        onTap: () => _startCall(peer, isVideo: true),
                      ),
                    ],
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildNonAppDeviceCard(
    PeerDevice device,
    double glass,
    bool isDark,
    Color ink,
    Color inkMuted,
  ) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Builder(
        builder: (tileCtx) => RubberElasticTap(
          pressedScale: 0.96,
          rubberSquashRatio: 0.25,
          stretchLimit: 16.0,
          stretchIntensity: 0.22,
          borderRadius: BorderRadius.circular(18),
          semanticLabel: device.name,
          onTap: () => _showNonAppDeviceInfo(
            device,
            anchorRect: anchorRectOf(tileCtx),
          ),
          child: LiquidGlassSurface(
            borderRadius: 18,
            glassStrength: glass * 0.85,
            liveBlur: false,
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
            child: Row(
              children: [
                SizedBox(
                  width: 44,
                  height: 36,
                  child: Center(
                    child: Icon(device.platformIcon, size: 20, color: inkMuted),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        device.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700, color: ink),
                      ),
                      Text(
                        device.mac != null
                            ? 'Connected to Wi-Fi · ${device.ip} · ${device.mac}'
                            : 'Connected to Wi-Fi · ${device.ip}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 11.2, color: inkMuted),
                      ),
                      Text(
                        'App not running on this device',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11,
                          color: isDark
                              ? LiquidGlassTheme.sageLeaf
                              : LiquidGlassTheme.emeraldSpruce,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ],
                  ),
                ),
                Icon(CupertinoIcons.chevron_forward, size: 16, color: inkMuted),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildActionButton({
    required IconData icon,
    required String label,
    required Color color,
    required VoidCallback onTap,
  }) {
    final isDark = LiquidGlassTheme.isDark(context);
    final labelColor = isDark
        ? LiquidGlassTheme.mintMist
        : Color.lerp(color, LiquidGlassTheme.obsidianPine, 0.28)!;
    return LiquidGlassTapButton(
      onTap: onTap,
      height: 38,
      borderRadius: 16,
      tintColor: color.withValues(alpha: isDark ? 0.24 : 0.14),
      accentWetColor: color,
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(icon, size: 14.5, color: labelColor),
          const SizedBox(width: 6),
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w700,
                color: labelColor,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildIconAction({
    required IconData icon,
    required Color color,
    required String semanticLabel,
    required VoidCallback onTap,
  }) {
    final isDark = LiquidGlassTheme.isDark(context);
    final iconColor = isDark
        ? LiquidGlassTheme.mintMist
        : Color.lerp(color, LiquidGlassTheme.obsidianPine, 0.25)!;
    return LiquidGlassTapButton(
      onTap: onTap,
      width: 38,
      height: 38,
      borderRadius: 19,
      stretchLimit: 15.0,
      stretchIntensity: 0.32,
      tintColor: color.withValues(alpha: isDark ? 0.24 : 0.14),
      accentWetColor: color,
      semanticLabel: semanticLabel,
      child: Icon(icon, size: 16, color: iconColor),
    );
  }
}
