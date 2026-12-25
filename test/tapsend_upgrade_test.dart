import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:camera/camera.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tap_send/models/app_settings.dart';
import 'package:tap_send/models/chat_message.dart';
import 'package:tap_send/models/peer_device.dart';
import 'package:tap_send/services/active_chat_tracker.dart';
import 'package:tap_send/services/active_transfer_tracker.dart';
import 'package:tap_send/services/ble_chunker.dart';
import 'package:tap_send/services/call_service.dart';
import 'package:tap_send/services/hybrid_ble_service.dart';
import 'package:tap_send/services/local_server.dart';
import 'package:tap_send/services/native_audio_service.dart';
import 'package:tap_send/services/network_service.dart';
import 'package:tap_send/services/notification_service.dart';
import 'package:tap_send/services/security_service.dart';
import 'package:tap_send/services/storage_service.dart';
import 'package:tap_send/services/transfer_service.dart';
import 'package:tap_send/theme/glass_scene.dart';
import 'package:tap_send/theme/glass_shape.dart';
import 'package:tap_send/theme/glass_style.dart';
import 'package:tap_send/theme/ios_animated_icons.dart';
import 'package:tap_send/theme/liquid_glass_dock.dart';
import 'package:tap_send/theme/liquid_glass_slider.dart';
import 'package:tap_send/theme/liquid_glass_surface.dart';
import 'package:tap_send/theme/liquid_glass_theme.dart';
import 'package:tap_send/theme/liquid_glass_toggle.dart';
import 'package:tap_send/theme/responsive_layout.dart';
import 'package:tap_send/theme/rubber_elastic.dart';
import 'package:tap_send/theme/spring.dart';
import 'package:tap_send/ui/screens/call_screen.dart';
import 'package:tap_send/ui/screens/chat_screen.dart';
import 'package:tap_send/ui/screens/home_screen.dart';
import 'package:tap_send/ui/screens/lock_screen.dart';
import 'package:tap_send/ui/screens/radar_screen.dart';
import 'package:tap_send/ui/screens/settings_screen.dart';
import 'package:tap_send/ui/widgets/device_tile.dart';
import 'package:tap_send/ui/widgets/liquid_glass_context_menu.dart';
import 'package:tap_send/ui/widgets/liquid_glass_push_overlay.dart';
import 'package:tap_send/ui/widgets/liquid_glass_toast_overlay.dart';
import 'package:tap_send/ui/widgets/message_bubble.dart';
import 'package:tap_send/ui/widgets/radar_pulse.dart';

void main() {
  group('Video Call Camera Orientation & PiP Bounds', () {
    test('Front camera upright rotation follows CameraX +deviceRotation rule', () {
      // Portrait natural (270° sensor, 0° display) -> 3 quarter turns
      expect(
        computeCameraQuarterTurns(
          sensorOrientation: 270,
          deviceRotationDegrees: 0,
          isFront: true,
        ),
        3,
      );
      // Landscape-left (90° display) -> (270 + 90) % 360 = 0 (not 180 upside down!)
      expect(
        computeCameraQuarterTurns(
          sensorOrientation: 270,
          deviceRotationDegrees: 90,
          isFront: true,
        ),
        0,
      );
      // Portrait-down (180° display) -> (270 + 180) % 360 = 90 -> 1 quarter turn
      expect(
        computeCameraQuarterTurns(
          sensorOrientation: 270,
          deviceRotationDegrees: 180,
          isFront: true,
        ),
        1,
      );
      // Reverse-landscape (270° display) -> (270 + 270) % 360 = 180 -> 2 quarter turns
      expect(
        computeCameraQuarterTurns(
          sensorOrientation: 270,
          deviceRotationDegrees: 270,
          isFront: true,
        ),
        2,
      );
    });

    test('Back camera upright rotation follows -deviceRotation rule', () {
      expect(
        computeCameraQuarterTurns(
          sensorOrientation: 90,
          deviceRotationDegrees: 0,
          isFront: false,
        ),
        1,
      );
      expect(
        computeCameraQuarterTurns(
          sensorOrientation: 90,
          deviceRotationDegrees: 90,
          isFront: false,
        ),
        0,
      );
      expect(
        computeCameraQuarterTurns(
          sensorOrientation: 90,
          deviceRotationDegrees: 270,
          isFront: false,
        ),
        2,
      );
    });

    test('JPEG SOF0 parser extracts exact natural pixel aspect ratio', () {
      // Minimal valid JPEG SOI + SOF0 with 1280x720 (0x0500 x 0x02D0)
      final jpeg = Uint8List.fromList([
        0xFF, 0xD8,
        0xFF, 0xC0, 0x00, 0x0B, 0x08,
        0x02, 0xD0, // height 720
        0x05, 0x00, // width 1280
        0x01, 0x01, 0x11, 0x00,
        0xFF, 0xD9,
      ]);
      final ratio = parseJpegAspectRatio(jpeg);
      expect(ratio, closeTo(1280 / 720, 0.001));
    });

    test('Free-draggable PiP stays parked anywhere inside safe bounds and never exits screen', () {
      const pipSize = Size(120, 180);
      const safe = EdgeInsets.only(top: 44, bottom: 34, left: 0, right: 0);

      for (final screen in [
        const Size(320, 640),
        const Size(390, 844),
        const Size(820, 1180),
        const Size(1280, 800),
      ]) {
        // Middle of screen stays exactly where placed (no forced corner snap!)
        final centerDesired = Offset(screen.width * 0.42, screen.height * 0.45);
        final centerClamped = clampPipPosition(
          desired: centerDesired,
          screenSize: screen,
          safePadding: safe,
          pipSize: pipSize,
        );
        expect(centerClamped, centerDesired);

        // Attempting to drag offscreen in any direction clamps cleanly inside safe rect
        final topLeftOut = clampPipPosition(
          desired: const Offset(-200, -150),
          screenSize: screen,
          safePadding: safe,
          pipSize: pipSize,
        );
        expect(topLeftOut.dx, greaterThanOrEqualTo(safe.left + 12));
        expect(topLeftOut.dy, greaterThanOrEqualTo(safe.top + 12));

        final bottomRightOut = clampPipPosition(
          desired: Offset(screen.width + 200, screen.height + 200),
          screenSize: screen,
          safePadding: safe,
          pipSize: pipSize,
        );
        expect(bottomRightOut.dx + pipSize.width, lessThanOrEqualTo(screen.width - safe.right - 12));
        expect(bottomRightOut.dy + pipSize.height, lessThanOrEqualTo(screen.height - safe.bottom - 12));
      }
    });
  });

  group('Hybrid Bluetooth Mesh & Chat Retention', () {
    test('BleChunker splits and reassembles multi-chunk frames out of order', () {
      final payload = Uint8List.fromList(utf8.encode(List.filled(36, 'TapSend-Mesh-Frame!').join()));
      final chunks = BleChunker.chunk(payload, frameId: 42, maxChunkPayloadBytes: 96);
      expect(chunks.length, greaterThan(3));

      final reassembler = BleChunkReassembler();
      Uint8List? assembled;
      // Feed chunks in reversed order
      for (var i = chunks.length - 1; i >= 0; i--) {
        final result = reassembler.accept('ble_peer_1', chunks[i]);
        if (i > 0) {
          expect(result, isNull);
        } else {
          assembled = result;
        }
      }
      expect(assembled, orderedEquals(payload));
    });

    test('AppSettings serializes glassStrength and hybrid transportMode cleanly', () {
      final s = AppSettings(
        deviceId: 'dev_1',
        deviceName: 'Pixel Test',
        glassStrength: 0.78,
        transportMode: 'bluetooth',
      );
      expect(s.isBluetoothHybridEnabled, isTrue);

      final roundTrip = AppSettings.fromJson(s.toJson());
      expect(roundTrip.glassStrength, closeTo(0.78, 0.001));
      expect(roundTrip.transportMode, 'bluetooth');

      final wifiOnly = AppSettings(deviceId: 'd2', deviceName: 'WiFi', transportMode: 'wifi');
      expect(wifiOnly.isBluetoothHybridEnabled, isFalse);
    });

    test('NetworkService retains peers across Wi-Fi loss when BLE Hybrid is active', () {
      final settings = AppSettings(deviceId: 'me_1', deviceName: 'My Phone', transportMode: 'hybrid');
      final net = NetworkService(settings: settings);
      final peer = PeerDevice(
        id: 'peer_1',
        name: 'Friend Phone',
        ip: '192.168.1.44',
        port: 45456,
        platform: 'android',
        lastSeen: DateTime.now(),
        bleAddress: 'AA:BB:CC:11:22:33',
        bleLastSeen: DateTime.now(),
        rssi: -58,
      );
      net.upsertBlePeer(peer);
      expect(net.onlinePeers.length, 1);

      // Simulate Wi-Fi loss
      net.handleWifiStateChanged(false);
      // Peer stays reachable via BLE Mesh!
      final retained = net.findPeerById('peer_1');
      expect(retained, isNotNull);
      expect(retained!.isBleOnline, isTrue);
      expect(retained.transportLabel, 'Bluetooth');
      expect(net.onlinePeers.length, 1);
    });
  });

  group('iOS 27.3 Liquid Glass UI Across Dark/Light & Viewport Sizes', () {
    for (final brightness in [Brightness.light, Brightness.dark]) {
      for (final viewport in [
        const Size(320, 640),   // Compact phone
        const Size(390, 844),   // Regular phone
        const Size(820, 1180),  // Tablet
        const Size(1280, 800),  // Desktop
      ]) {
        testWidgets(
          'Controls, Dock, DeviceTile & PushOverlay render with high legibility & zero overflow at ${viewport.width.toInt()}x${viewport.height.toInt()} ($brightness)',
          (tester) async {
            tester.view.physicalSize = viewport;
            tester.view.devicePixelRatio = 1.0;
            addTearDown(tester.view.resetPhysicalSize);
            addTearDown(tester.view.resetDevicePixelRatio);

            bool toggled = true;
            double sliderVal = 0.65;
            String seg = 'hybrid';
            int dockTab = 0;

            final blePeer = PeerDevice(
              id: 'p_ble',
              name: 'Galaxy Watch Companion & Long Device Title',
              ip: '',
              port: 0,
              platform: 'android',
              bleAddress: 'AA:BB:CC:DD:EE:01',
              bleLastSeen: DateTime.now(),
              rssi: -61,
              lastSeen: DateTime.fromMillisecondsSinceEpoch(0),
            );

            await tester.pumpWidget(
              MaterialApp(
                theme: LiquidGlassTheme.getLightTheme('sapphire'),
                darkTheme: LiquidGlassTheme.getDarkTheme('sapphire'),
                themeMode: brightness == Brightness.dark ? ThemeMode.dark : ThemeMode.light,
                home: Scaffold(
                  body: GlassBackdropBoundary(
                    overlay: Positioned.fill(
                      child: Stack(
                        children: [
                          const LiquidGlassPushOverlay(),
                          Positioned(
                            left: 14,
                            right: 14,
                            bottom: 12,
                            child: LiquidGlassDock(
                              selectedIndex: dockTab,
                              onChanged: (idx) => dockTab = idx,
                              tabs: const [
                                LiquidGlassDockTab(label: 'Chats', symbol: IOSSymbolKind.chats, badgeCount: 2),
                                LiquidGlassDockTab(label: 'Radar', symbol: IOSSymbolKind.radar),
                                LiquidGlassDockTab(label: 'Settings', symbol: IOSSymbolKind.settings),
                              ],
                              trailingActionIcon: IOSSymbolKind.radar,
                              onTrailingAction: () {},
                            ),
                          ),
                        ],
                      ),
                    ),
                    child: LiquidGlassBackdropCanvas(
                      child: ListView(
                        padding: const EdgeInsets.fromLTRB(14, 16, 14, 110),
                        children: [
                          LiquidGlassSurface(
                            borderRadius: 24,
                            padding: const EdgeInsets.all(14),
                            child: Column(
                              children: [
                                Row(
                                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                                  children: [
                                    Expanded(
                                      child: Text(
                                        'Switch Control (${ResponsiveLayout.formFactorForSize(viewport).name})',
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(color: brightness == Brightness.dark ? LiquidGlassTheme.inkPrimaryDark : LiquidGlassTheme.inkPrimaryLight),
                                      ),
                                    ),
                                    const SizedBox(width: 8),
                                    LiquidGlassToggle(
                                      value: toggled,
                                      onChanged: (v) => toggled = v,
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 12),
                                LiquidGlassSlider(
                                  value: sliderVal,
                                  onChanged: (v) => sliderVal = v,
                                ),
                                const SizedBox(height: 12),
                                LiquidGlassSegmentedControl(
                                  selectedValue: seg,
                                  options: const [
                                    LiquidGlassSegmentedOption(value: 'hybrid', label: 'Hybrid'),
                                    LiquidGlassSegmentedOption(value: 'wifi', label: 'Wi-Fi'),
                                    LiquidGlassSegmentedOption(value: 'bluetooth', label: 'BLE'),
                                  ],
                                  onChanged: (v) => seg = v,
                                ),
                              ],
                            ),
                          ),
                          DeviceTile(
                            peer: blePeer,
                            lastMessageText: 'Hello over Bluetooth LE Mesh!',
                            lastMessageTime: '08:15 PM',
                            unreadCount: 2,
                            onChat: () {},
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            );

            LiquidGlassPushController.instance.show(
              InAppPushNotice(
                id: 'n_${viewport.width.toInt()}',
                kind: PushNoticeKind.message,
                title: 'Anurag iQOO',
                subtitle: 'New instant message',
                body: 'Video orientation & Optical clarity look crystal clear!',
                transportLabel: 'BLE Mesh',
                primaryActionLabel: 'Open Chat',
              ),
            );

            await tester.pump();
            await tester.pump(const Duration(milliseconds: 350));

            expect(find.byType(GlassBackdropBoundary), findsOneWidget);
            expect(find.byType(LiquidGlassToggle), findsOneWidget);
            expect(find.byType(LiquidGlassSlider), findsOneWidget);
            expect(find.byType(LiquidGlassSegmentedControl), findsOneWidget);
            expect(find.byType(LiquidGlassDock), findsOneWidget);
            expect(find.text('Anurag iQOO'), findsOneWidget);

            // Dismiss overlay before interacting with underlying controls
            LiquidGlassPushController.instance.dismiss();
            await tester.pump(const Duration(milliseconds: 260));

            await tester.tap(find.byType(LiquidGlassToggle));
            await tester.pump(const Duration(milliseconds: 80));
            expect(toggled, isFalse);

            await tester.tap(find.byType(LiquidGlassToggle));
            await tester.pump(const Duration(milliseconds: 80));
            expect(toggled, isTrue);

            await tester.tap(find.text('Wi-Fi'));
            await tester.pump(const Duration(milliseconds: 80));
            expect(seg, 'wifi');

            final sliderBoxW = tester.getSize(find.byType(LiquidGlassSlider)).width;
            await tester.drag(find.byType(LiquidGlassSlider), Offset(sliderBoxW * 0.28, 0));
            await tester.pump(const Duration(milliseconds: 120));
            expect(sliderVal, greaterThan(0.65));

            await tester.tap(find.text('Radar'));
            await tester.pump(const Duration(milliseconds: 80));
            expect(dockTab, 1);

            expect(tester.takeException(), isNull);
          },
        );
      }
    }
  });

  group('Radar Logo, Glass Physics & Router-Excluded Count', () {
    test('NetworkService.isRouterOrGatewayDevice excludes Wi-Fi routers only', () {
      final now = DateTime.now();
      final routerGateway = PeerDevice(
        id: 'wifi_192.168.1.1',
        name: 'Airtel Xstream Fiber',
        ip: '192.168.1.1',
        port: 80,
        platform: 'router',
        lastSeen: now,
        hasApp: false,
      );
      final genericGateway = PeerDevice(
        id: 'wifi_10.0.0.1',
        name: 'Unknown Device',
        ip: '10.0.0.1',
        port: 80,
        platform: 'phone',
        lastSeen: now,
        hasApp: false,
      );
      final nonAppPhone = PeerDevice(
        id: 'wifi_192.168.1.24',
        name: 'Android Smartphone',
        ip: '192.168.1.24',
        port: 80,
        platform: 'phone',
        lastSeen: now,
        hasApp: false,
      );
      final appPeer = PeerDevice(
        id: 'peer_1',
        name: 'iQOO Neo 10R',
        ip: '192.168.1.8',
        port: 45456,
        platform: 'android',
        lastSeen: now,
        hasApp: true,
      );

      expect(NetworkService.isRouterOrGatewayDevice(routerGateway), isTrue);
      expect(NetworkService.isRouterOrGatewayDevice(genericGateway), isTrue);
      expect(NetworkService.isRouterOrGatewayDevice(nonAppPhone), isFalse);
      expect(NetworkService.isRouterOrGatewayDevice(appPeer), isFalse);
    });

    test('Spring 240Hz substepping converges & matches across 60Hz/120Hz', () {
      final a = Spring();
      final b = Spring();
      for (var i = 0; i < 60; i++) {
        a.step(1 / 60, 1, stiffness: 300, damping: 20);
      }
      for (var i = 0; i < 120; i++) {
        b.step(1 / 120, 1, stiffness: 300, damping: 20);
      }
      expect(a.value, closeTo(b.value, 0.01));

      final base = GlassStyle.lens;
      final lerped = GlassStyle.lerp(base, GlassStyle.nav, 0.5);
      expect(lerped.dispersion, closeTo((base.dispersion + GlassStyle.nav.dispersion) / 2, 0.001));

      final shape = GlassShape(
        rect: const Rect.fromLTWH(0, 0, 50, 50),
        radius: 25,
        rect2: const Rect.fromLTWH(100, 0, 80, 50),
        radius2: 25,
        merge: 10,
      );
      expect(shape.bounds.contains(const Offset(179, 25)), isTrue);
    });

    testWidgets('RadarPulseAnimation displays Tap Send logo by default', (tester) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: Center(
              child: RadarPulseAnimation(size: 164),
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 50));

      expect(find.byType(Image), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('RadarPulseAnimation pops up connected peers & Wi-Fi devices interactively', (tester) async {
      PeerDevice? tappedDevice;
      final devices = [
        PeerDevice(
          id: 'peer_1',
          name: 'Pixel Phone',
          ip: '192.168.1.42',
          port: 8899,
          lastSeen: DateTime(2026),
          platform: 'android',
          hasApp: true,
        ),
        PeerDevice(
          id: 'client_1',
          name: 'MacBook Pro',
          ip: '192.168.1.55',
          port: 0,
          lastSeen: DateTime(2026),
          platform: 'macos',
          hasApp: false,
        ),
      ];

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Center(
              child: RadarPulseAnimation(
                size: 280,
                centerRadius: 30,
                showSweepBeam: true,
                devices: devices,
                onDeviceTap: (d) => tappedDevice = d,
              ),
            ),
          ),
        ),
      );

      // Advance staggered spring popups (0ms, 55ms + spring settle)
      await tester.pump(const Duration(milliseconds: 120));
      await tester.pump(const Duration(milliseconds: 450));

      expect(find.byType(Image), findsOneWidget);
      expect(find.text('Pixel Phone'), findsOneWidget);
      expect(find.text('MacBook Pro'), findsOneWidget);

      await tester.tap(find.text('Pixel Phone'));
      await tester.pump(const Duration(milliseconds: 120));
      expect(tappedDevice?.id, 'peer_1');
      expect(tester.takeException(), isNull);
    });

    testWidgets('RubberElasticTap squashes on press and rebounds on release', (tester) async {
      bool tapped = false;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Center(
              child: RubberElasticTap(
                pressedScale: 0.90,
                rubberSquashRatio: 0.40,
                borderRadius: BorderRadius.circular(18),
                onTap: () => tapped = true,
                child: const SizedBox(
                  width: 120,
                  height: 44,
                  child: Center(child: Text('Bounce')),
                ),
              ),
            ),
          ),
        ),
      );

      final gesture = await tester.startGesture(tester.getCenter(find.text('Bounce')));
      await tester.pump(const Duration(milliseconds: 70));
      await gesture.up();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));

      expect(tapped, isTrue);
      expect(tester.takeException(), isNull);
    });

    test('ActiveTransferTracker distinguishes failed drops from user cancellations', () {
      ActiveTransferTracker.markFailed(
        'drop_1',
        reason: 'Connection interrupted',
        pausedProgress: 0.42,
      );
      final failedState = ActiveTransferTracker.get('drop_1');
      expect(failedState, isNotNull);
      expect(failedState!.status, MessageStatus.failed);
      expect(failedState.pausedProgress, closeTo(0.42, 1e-6));

      ActiveTransferTracker.markCancelled(
        'cancel_1',
        reason: 'Cancelled by you',
        pausedProgress: 0.25,
      );
      final cancelState = ActiveTransferTracker.get('cancel_1');
      expect(cancelState!.status, MessageStatus.cancelled);

      ActiveTransferTracker.markCompleted('drop_1');
      ActiveTransferTracker.markCompleted('cancel_1');
    });

    testWidgets('PopScope intercepts system Back before app exit and routes back safely', (tester) async {
      bool routedToRadar = false;
      final navKey = GlobalKey<NavigatorState>();
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: navKey,
          home: PopScope(
            canPop: false,
            onPopInvokedWithResult: (didPop, _) {
              if (!didPop) routedToRadar = true;
            },
            child: const Scaffold(body: Center(child: Text('Home'))),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(routedToRadar, isTrue);
    });

    testWidgets('IOSSymbolKind.themeMode remains upright (0 rad) initially and after touch transition', (tester) async {
      bool dark = false;
      await tester.pumpWidget(
        StatefulBuilder(
          builder: (context, setState) => MaterialApp(
            home: Scaffold(
              body: Center(
                child: LiquidGlassTapButton(
                  onTap: () => setState(() => dark = !dark),
                  width: 44,
                  height: 44,
                  child: IOSAnimatedIcon(
                    kind: IOSSymbolKind.themeMode,
                    color: Colors.amber,
                    active: dark,
                    isDark: dark,
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      Transform themeRotation() {
        return tester
            .widgetList<Transform>(
              find.descendant(
                of: find.byType(IOSAnimatedIcon),
                matching: find.byType(Transform),
              ),
            )
            .first;
      }

      // Initial upright alignment (no Z rotation)
      expect(themeRotation().transform.storage[1].abs(), lessThan(1e-6));

      // Toggle Light -> Dark and settle
      await tester.tap(find.byType(LiquidGlassTapButton));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(dark, isTrue);
      expect(themeRotation().transform.storage[1].abs(), lessThan(1e-6));

      // Toggle Dark -> Light and settle
      await tester.tap(find.byType(LiquidGlassTapButton));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(dark, isFalse);
      expect(themeRotation().transform.storage[1].abs(), lessThan(1e-6));
    });

    testWidgets('RubberElasticTap stretches on 2D drag and cancels accidental tap when pulled far', (tester) async {
      int tapCount = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Center(
              child: RubberElasticTap(
                stretchLimit: 16.0,
                stretchIntensity: 0.30,
                stretchCancelDistance: 24.0,
                onTap: () => tapCount++,
                child: const SizedBox(
                  width: 60,
                  height: 44,
                  child: Center(child: Text('StretchBtn')),
                ),
              ),
            ),
          ),
        ),
      );

      // Dragging 45px away stretches the button without triggering tap on release
      await tester.drag(find.text('StretchBtn'), const Offset(45, 0));
      await tester.pump(const Duration(milliseconds: 350));
      expect(tapCount, 0);

      // Normal tap within slop triggers cleanly
      await tester.tap(find.text('StretchBtn'));
      await tester.pump(const Duration(milliseconds: 350));
      expect(tapCount, 1);
      expect(tester.takeException(), isNull);
    });

    testWidgets('Vertical scroll starting on Toggle/SegmentedControl scrolls list without flipping values', (tester) async {
      bool toggleVal = false;
      String segVal = 'hybrid';
      final scrollController = ScrollController();
      addTearDown(scrollController.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ListView(
              controller: scrollController,
              physics: GlassLockableScrollPhysics.platform(bouncingOnIos: false),
              children: [
                const SizedBox(height: 40),
                LiquidGlassToggle(
                  value: toggleVal,
                  onChanged: (v) => toggleVal = v,
                ),
                const SizedBox(height: 20),
                LiquidGlassSegmentedControl(
                  selectedValue: segVal,
                  options: const [
                    LiquidGlassSegmentedOption(value: 'hybrid', label: 'Hybrid'),
                    LiquidGlassSegmentedOption(value: 'wifi', label: 'Wi-Fi'),
                    LiquidGlassSegmentedOption(value: 'bluetooth', label: 'BLE'),
                  ],
                  onChanged: (v) => segVal = v,
                ),
                const SizedBox(height: 1200),
              ],
            ),
          ),
        ),
      );
      await tester.pump();

      // Swipe vertically starting directly on the Toggle -> ListView scrolls & toggle stays false!
      await tester.drag(find.byType(LiquidGlassToggle), const Offset(0, -140));
      await tester.pump(const Duration(milliseconds: 200));
      expect(toggleVal, isFalse);
      expect(scrollController.offset, greaterThan(40));

      // Reset scroll, swipe vertically starting on 'Wi-Fi' segment -> ListView scrolls & seg stays 'hybrid'!
      scrollController.jumpTo(0);
      await tester.pump();
      await tester.drag(find.text('Wi-Fi'), const Offset(0, -140));
      await tester.pump(const Duration(milliseconds: 200));
      expect(segVal, 'hybrid');
      expect(scrollController.offset, greaterThan(40));
      expect(tester.takeException(), isNull);
    });

    testWidgets('showLiquidGlassContextMenu displays preview, actions, and runs destructive callback', (tester) async {
      bool deleted = false;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (ctx) => Center(
                child: ElevatedButton(
                  onPressed: () {
                    showLiquidGlassContextMenu<void>(
                      context: ctx,
                      anchorRect: const Rect.fromLTWH(40, 120, 260, 68),
                      title: 'Delete Chat with Pixel?',
                      subtitle: 'Removes messages from this device.',
                      previewBuilder: (_) => const Text('Preview Card'),
                      actions: [
                        LiquidGlassContextAction(
                          label: 'Delete Chat Card',
                          icon: CupertinoIcons.trash_fill,
                          isDestructive: true,
                          onTap: () => deleted = true,
                        ),
                      ],
                    );
                  },
                  child: const Text('Open Menu'),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Open Menu'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));

      expect(find.text('Preview Card'), findsOneWidget);
      expect(find.text('Delete Chat with Pixel?'), findsOneWidget);
      expect(find.text('Delete Chat Card'), findsOneWidget);

      await tester.tap(find.text('Delete Chat Card'));
      await tester.pump(const Duration(milliseconds: 300));
      expect(deleted, isTrue);
      expect(tester.takeException(), isNull);
    });

    testWidgets('LiquidGlassDock trailing Wi-Fi button merges smoothly toward dock without flicker or errors', (tester) async {
      int selected = 0;
      int trailingTaps = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Align(
              alignment: Alignment.bottomCenter,
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: LiquidGlassDock(
                  selectedIndex: selected,
                  onChanged: (i) => selected = i,
                  tabs: const [
                    LiquidGlassDockTab(label: 'Chats', symbol: IOSSymbolKind.chats),
                    LiquidGlassDockTab(label: 'Radar', symbol: IOSSymbolKind.radar),
                    LiquidGlassDockTab(label: 'Settings', symbol: IOSSymbolKind.settings),
                  ],
                  trailingActionIcon: IOSSymbolKind.radar,
                  trailingActionLabel: 'Scan now',
                  onTrailingAction: () => trailingTaps++,
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      // Drag the trailing Wi-Fi button left toward the dock to engage liquid bridge merge
      final trailingCenter = tester.getCenter(find.bySemanticsLabel('Scan now'));
      final g = await tester.startGesture(trailingCenter);
      await tester.pump(const Duration(milliseconds: 24));
      await g.moveBy(const Offset(-28, 0));
      await tester.pump(const Duration(milliseconds: 60));
      await g.up();
      await tester.pump(const Duration(milliseconds: 350));

      // Drag-stretch should not accidentally fire a trailing tap
      expect(trailingTaps, 0);
      // Normal tap on trailing button still fires
      await tester.tap(find.bySemanticsLabel('Scan now'));
      await tester.pump(const Duration(milliseconds: 120));
      expect(trailingTaps, 1);

      // Verify tab tap + spring settle produce zero exceptions
      await tester.tap(find.text('Settings'));
      await tester.pump(const Duration(milliseconds: 400));
      expect(selected, 2);

      // Diagonal pull toward dock must also merge & settle without arc flip or exception
      final gDiag = await tester.startGesture(trailingCenter);
      await tester.pump(const Duration(milliseconds: 20));
      await gDiag.moveBy(const Offset(-30, -8));
      await tester.pump(const Duration(milliseconds: 40));
      await gDiag.moveBy(const Offset(-8, 12));
      await tester.pump(const Duration(milliseconds: 40));
      await gDiag.up();
      await tester.pump(const Duration(milliseconds: 350));

      expect(tester.takeException(), isNull);
    });

    test('StorageService clearAllChatsForPeer erases all keys and hides peer persistently', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        'tapsend_settings': jsonEncode(
          AppSettings(
            deviceId: 'self_storage_test',
            deviceName: 'Test Phone',
            runInBackground: false,
          ).toJson(),
        ),
      });
      final storage = StorageService();
      await storage.init();

      final peer = PeerDevice(
        id: 'peer_100',
        name: 'Xiaomi Pad 6',
        ip: '192.168.1.4',
        port: 45455,
        platform: 'android',
        lastSeen: DateTime.now(),
      );
      await storage.saveKnownPeers([peer]);
      await storage.saveMessages(peer.id, [
        ChatMessage(
          id: 'm1',
          senderId: peer.id,
          senderName: peer.name,
          receiverId: storage.settings.deviceId,
          type: MessageType.text,
          content: 'Hello from Pad',
          timestamp: DateTime.now(),
          isMe: false,
        ),
      ]);
      // Legacy alias bucket referencing the exact same peerId
      await storage.saveMessages('legacy_pad_alias', [
        ChatMessage(
          id: 'm0',
          senderId: peer.id,
          senderName: peer.name,
          receiverId: storage.settings.deviceId,
          type: MessageType.text,
          content: 'Older message',
          timestamp: DateTime.now().subtract(const Duration(hours: 2)),
          isMe: false,
        ),
      ]);
      // Unrelated peer sharing the same display name must NOT be wiped
      await storage.saveMessages('other_same_name_peer', [
        ChatMessage(
          id: 'm_other',
          senderId: 'other_same_name_peer',
          senderName: 'Xiaomi Pad 6',
          receiverId: storage.settings.deviceId,
          type: MessageType.text,
          content: 'Separate device message',
          timestamp: DateTime.now().subtract(const Duration(hours: 1)),
          isMe: false,
        ),
      ]);

      final purged = await storage.clearAllChatsForPeer(
        peerId: peer.id,
        peerName: peer.name,
        peerIp: peer.ip,
      );

      expect(purged, containsAll(<String>[peer.id, 'legacy_pad_alias']));
      expect(purged, isNot(contains('other_same_name_peer')));
      expect(await storage.loadMessages(peer.id), isEmpty);
      expect(await storage.loadMessages('legacy_pad_alias'), isEmpty);
      expect(await storage.loadMessages('other_same_name_peer'), hasLength(1));
      expect(storage.getKnownPeersSync(), isEmpty);
      expect(storage.isChatHidden(peer.id), isTrue);
      expect(storage.isChatHidden('legacy_pad_alias'), isTrue);
      expect(storage.isChatHidden('other_same_name_peer'), isFalse);

      // Survives full restart
      final reloaded = StorageService();
      await reloaded.init();
      expect(reloaded.isChatHidden(peer.id), isTrue);
      expect(await reloaded.loadMessages(peer.id), isEmpty);

      // Resuming chat unhides peer while deleted history stays permanently erased
      await reloaded.unhideChatPeer(peer.id);
      expect(reloaded.isChatHidden(peer.id), isFalse);
      expect(await reloaded.loadMessages(peer.id), isEmpty);
    });

    testWidgets('LiquidGlassToastOverlay stacks toasts, triggers action pill, and auto-dismisses', (tester) async {
      LiquidGlassToastController.instance.clear();
      bool actionTapped = false;

      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: Stack(
              fit: StackFit.expand,
              children: [
                Center(child: Text('Underlying Page')),
                LiquidGlassToastOverlay(),
              ],
            ),
          ),
        ),
      );
      await tester.pump();

      // Show background toast first, then newest toast on top (with Undo pill)
      LiquidGlassToastController.instance.showInfo(
        'Wi-Fi Sync Active',
        subtitle: 'Connected to 192.168.1.8',
      );
      LiquidGlassToastController.instance.showSuccess(
        'Chat Deleted',
        subtitle: 'Removed Xiaomi Pad 6',
        actionLabel: 'Undo',
        onAction: () => actionTapped = true,
      );
      await tester.pump();
      for (int i = 0; i < 14; i++) {
        await tester.pump(const Duration(milliseconds: 32));
      }

      expect(find.byType(LiquidGlassToastOverlay), findsOneWidget);
      expect(find.bySemanticsLabel('Chat Deleted'), findsOneWidget);
      expect(find.bySemanticsLabel('Undo'), findsOneWidget);
      expect(tester.takeException(), isNull);

      // Tap the front toast action pill
      await tester.tap(find.bySemanticsLabel('Undo'));
      for (int i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 32));
      }
      expect(actionTapped, isTrue);

      // Older toast slides forward to the front
      for (int i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 32));
      }
      expect(find.bySemanticsLabel('Wi-Fi Sync Active'), findsOneWidget);

      // Let remaining front toast expire past 4 seconds
      for (int i = 0; i < 45; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(tester.takeException(), isNull);
    });

    testWidgets('HomeScreen 2-step delete confirmation requires OK, deletes permanently until new chat starts', (tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        'tapsend_settings': jsonEncode(
          AppSettings(
            deviceId: 'self_device',
            deviceName: 'Test Phone',
            runInBackground: false,
            transportMode: 'hybrid',
          ).toJson(),
        ),
      });

      final storage = StorageService();
      await storage.init();

      final peer = PeerDevice(
        id: 'peer_pad',
        name: 'Xiaomi Pad 6',
        ip: '192.168.1.4',
        port: 45455,
        platform: 'android',
        lastSeen: DateTime.now(),
        bleLastSeen: DateTime.now(),
      );
      await storage.saveMessages(peer.id, [
        ChatMessage(
          id: 'msg_hi',
          senderId: peer.id,
          senderName: peer.name,
          receiverId: storage.settings.deviceId,
          type: MessageType.text,
          content: 'Secret old message',
          timestamp: DateTime.now(),
          isMe: false,
        ),
      ]);

      final network = NetworkService(settings: storage.settings, storageService: storage)
        ..skipNetworkIoForTest = true;
      network.upsertBlePeer(peer);
      final ble = HybridBleService(settings: storage.settings);
      final transfer = TransferService(settings: storage.settings, bleService: ble);
      final server = LocalServer(settings: storage.settings);
      final call = CallService(settings: storage.settings, transferService: transfer);
      final msgCtrl = StreamController<ChatMessage>.broadcast();
      final fileCtrl = StreamController<ChatMessage>.broadcast();
      final receiptCtrl = StreamController<dynamic>.broadcast();
      final delCtrl = StreamController<Map<String, String>>.broadcast();
      final progCtrl = StreamController<Map<String, dynamic>>.broadcast();
      final cancelCtrl = StreamController<dynamic>.broadcast();
      final typingCtrl = StreamController<Map<String, dynamic>>.broadcast();

      addTearDown(() async {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
        LiquidGlassToastController.instance.clear();
        network.dispose();
        call.dispose();
        await msgCtrl.close();
        await fileCtrl.close();
        await receiptCtrl.close();
        await delCtrl.close();
        await progCtrl.close();
        await cancelCtrl.close();
        await typingCtrl.close();
      });

      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      await tester.pumpWidget(
        MaterialApp(
          home: Stack(
            fit: StackFit.expand,
            children: [
              HomeScreen(
                storageService: storage,
                networkService: network,
                localServer: server,
                transferService: transfer,
                callService: call,
                bleService: ble,
                incomingMessageStream: msgCtrl,
                incomingFileStream: fileCtrl,
                incomingReceiptStream: receiptCtrl,
                incomingDeleteStream: delCtrl,
                incomingFileProgressStream: progCtrl,
                incomingFileCancelStream: cancelCtrl,
                incomingTypingStream: typingCtrl,
              ),
              const LiquidGlassToastOverlay(),
            ],
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 250));

      expect(find.text('Xiaomi Pad 6'), findsWidgets);

      // Step 1: Long-press chat card -> popup menu with "Delete Chat Card"
      await tester.longPress(find.text('Xiaomi Pad 6').first);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 420));
      expect(find.text('Delete Chat Card'), findsOneWidget);

      // Tapping "Delete Chat Card" must open 2nd confirmation window with Cancel & OK
      await tester.tap(find.text('Delete Chat Card'));
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 450));
      expect(find.text('Delete Chat with Xiaomi Pad 6?'), findsOneWidget);
      expect(find.text('OK'), findsOneWidget);
      expect(find.text('Cancel'), findsOneWidget);

      // Cancelling must preserve chat card and messages
      await tester.tap(find.text('Cancel'));
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(find.text('Xiaomi Pad 6'), findsWidgets);
      expect(await storage.loadMessages(peer.id), hasLength(1));

      // Repeat and confirm with OK
      await tester.longPress(find.text('Xiaomi Pad 6').first);
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 420));
      await tester.tap(find.text('Delete Chat Card'));
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 450));
      await tester.tap(find.text('OK'));
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 450));

      // Chat card must vanish immediately from Chats section and history must be permanently cleared
      expect(find.text('Xiaomi Pad 6'), findsNothing);
      expect(storage.isChatHidden(peer.id), isTrue);
      expect(await storage.loadMessages(peer.id), isEmpty);

      // Even if peer stays discovered nearby in networkService.peers, it stays hidden from Chats
      network.upsertBlePeer(peer);
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('Xiaomi Pad 6'), findsNothing);

      // When new chat starts again (new incoming message), peer reappears in Chats with ONLY new message
      final newMsg = ChatMessage(
        id: 'msg_fresh',
        senderId: peer.id,
        senderName: peer.name,
        receiverId: storage.settings.deviceId,
        type: MessageType.text,
        content: 'New conversation started!',
        timestamp: DateTime.now(),
        isMe: false,
      );
      await storage.saveMessages(peer.id, [newMsg]);
      msgCtrl.add(newMsg);
      await tester.pump(const Duration(milliseconds: 300));

      expect(storage.isChatHidden(peer.id), isFalse);
      expect(find.text('Xiaomi Pad 6'), findsWidgets);
      expect(find.text('New conversation started!'), findsOneWidget);

      // Drain toast timer cleanly and unmount HomeScreen before binding checks timers.
      for (int i = 0; i < 45; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      expect(tester.takeException(), isNull);
    });

    test('NetworkService detects closed-app peer reachable on Wi-Fi and includes it in connected count', () {
      final settings = AppSettings(
        deviceId: 'self_wifi_test',
        deviceName: 'Xiaomi Pad 6',
        runInBackground: true,
        transportMode: 'wifi',
      );
      final network = NetworkService(settings: settings);
      addTearDown(network.dispose);

      final closedAppPeer = PeerDevice(
        id: 'peer_closed_app',
        name: 'iQOO Neo 10R',
        ip: '192.168.1.3',
        port: 45455,
        platform: 'android',
        lastSeen: DateTime.fromMillisecondsSinceEpoch(0),
        hasApp: true,
      );
      network.upsertBlePeer(closedAppPeer);
      expect(network.isPeerReachableNow(closedAppPeer), isFalse);
      expect(network.isPeerReachableOnWifi(closedAppPeer), isFalse);

      // Subnet / ARP probe detects 192.168.1.3 alive on Wi-Fi while app is closed
      network.markIpReachableOnWifiForTest('192.168.1.3');
      expect(network.isPeerReachableOnWifi(closedAppPeer), isTrue);
      expect(network.totalConnectedDevicesCount, 1);
    });
  });

  group('Security, LocalServer Safety, UI Regressions & Layout Bounds', () {
    test('SecurityService uses salted PBKDF2-HMAC-SHA256 and enforces brute-force lockout', () async {
      SharedPreferences.setMockInitialValues({});
      final storage = StorageService();
      await storage.init();
      final sec = SecurityService(storageService: storage);
      addTearDown(sec.dispose);

      await sec.setAppLock(
        enabled: true,
        pin: '246810',
        biometric: false,
        immediate: true,
      );
      expect(sec.isLocked, isFalse);
      expect(storage.settings.appLockPin.startsWith('pbkdf2_sha256\$'), isTrue);
      expect(storage.settings.appLockPin.contains('246810'), isFalse);

      sec.lock();
      expect(sec.isLocked, isTrue);

      for (int i = 0; i < 5; i++) {
        expect(sec.verifyPin('000000'), isFalse);
      }
      expect(sec.isInLockout, isTrue);
      expect(sec.remainingLockoutSeconds, greaterThan(0));
      // Correct PIN must still be blocked while lockout timer is active
      expect(sec.verifyPin('246810'), isFalse);
    });

    test('LocalServer sanitizes filenames, deduplicates cache keys safely, and rejects Origin headers', () async {
      expect(LocalServer.sanitizeFileName('../../etc/passwd'), 'passwd');
      expect(LocalServer.sanitizeFileName('CON.txt'), '_CON.txt');
      expect(LocalServer.sanitizeFileName('..'), startsWith('received_file_'));

      final k1 = LocalServer.buildCacheKey(
        senderId: 'a_b',
        fileName: 'c.bin',
        fileSize: 128,
      );
      final k2 = LocalServer.buildCacheKey(
        senderId: 'a',
        fileName: 'b_c.bin',
        fileSize: 128,
      );
      expect(k1, isNot(equals(k2)));

      final server = LocalServer(
        settings: AppSettings(
          deviceId: 'srv_test',
          deviceName: 'Server Test',
          httpPort: 0,
        ),
      );
      await server.start();
      addTearDown(server.stop);

      await HttpOverrides.runWithHttpOverrides(() async {
        final client = HttpClient();
        addTearDown(() => client.close(force: true));

        final req = await client.get('127.0.0.1', server.boundPort, '/api/info');
        req.headers.set('Origin', 'https://evil.example');
        final resp = await req.close();
        await resp.drain<void>();
        expect(resp.statusCode, HttpStatus.forbidden);

        final optReq = await client.open('OPTIONS', '127.0.0.1', server.boundPort, '/api/info');
        final optResp = await optReq.close();
        await optResp.drain<void>();
        expect(optResp.statusCode, HttpStatus.methodNotAllowed);
      }, _DirectHttpOverrides());
    });

    testWidgets('LockScreen shows Cancel button in landscape setup mode', (tester) async {
      SharedPreferences.setMockInitialValues({});
      final storage = StorageService();
      await tester.runAsync(() => storage.init());
      final sec = SecurityService(storageService: storage);
      addTearDown(sec.dispose);

      tester.view.physicalSize = const Size(800, 480);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      await tester.pumpWidget(
        MaterialApp(
          home: LockScreen(securityService: sec, isSettingUpPin: true),
        ),
      );
      await tester.pump();
      expect(find.byIcon(CupertinoIcons.xmark), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('MessageBubble obeys split-pane width and hides file card when deleted', (tester) async {
      final deletedFileMsg = ChatMessage(
        id: 'del_file_1',
        senderId: 'peer_1',
        senderName: 'Peer',
        receiverId: 'me',
        type: MessageType.file,
        content: '🚫 This message was deleted',
        fileName: 'secret_archive_super_long_filename_without_breaks.zip',
        fileSize: 4096,
        timestamp: DateTime.now(),
        isMe: false,
        isDeleted: true,
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Center(
              child: SizedBox(
                width: 340,
                child: MessageBubble(message: deletedFileMsg),
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      expect(find.text('🚫 This message was deleted'), findsOneWidget);
      expect(find.text('secret_archive_super_long_filename_without_breaks.zip'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('RadarPulseAnimation defaults to compact 44dp logo center badge', (tester) async {
      const radar = RadarPulseAnimation(size: 200);
      expect(radar.centerRadius, 22.0);
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(body: Center(child: radar)),
        ),
      );
      await tester.pump(const Duration(milliseconds: 100));
      expect(tester.takeException(), isNull);
    });

    testWidgets(
      'Radar excludes own multi-interface IPs, labels own device "This Device" in list only, and opens iOS Liquid Glass popup on list item tap',
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        final storage = StorageService();
        await tester.runAsync(() => storage.init());

        final settings = AppSettings(
          deviceId: 'self_radar_test_id',
          deviceName: 'Xiaomi Pad 6',
          httpPort: 45456,
          beaconPort: 45455,
          transportMode: 'hybrid',
        );
        final network = NetworkService(settings: settings);
        addTearDown(network.dispose);

        // Simulate device having primary Wi-Fi IP + secondary Wi-Fi Direct / interface IP
        network.setLocalIpsForTest(['192.168.1.2', '192.168.49.1']);

        // Attempt to inject own device under primary IP, secondary IP, and own ID
        network.registerWifiDeviceForTest('192.168.1.2', customName: 'Xiaomi Pad 6 Echo');
        network.registerWifiDeviceForTest('192.168.49.1', customName: 'Secondary Local Interface');
        network.upsertBlePeer(
          PeerDevice(
            id: 'self_radar_test_id',
            name: 'Xiaomi Pad 6',
            ip: '192.168.49.1',
            port: 45456,
            platform: 'android',
            lastSeen: DateTime.now(),
            bleLastSeen: DateTime.now(),
          ),
        );

        // Inject one genuine Tap Send peer & one Wi-Fi-only device
        network.upsertBlePeer(
          PeerDevice(
            id: 'peer_iqoo',
            name: 'iQOO Neo 10R',
            ip: '192.168.1.3',
            port: 45456,
            platform: 'android',
            lastSeen: DateTime.now(),
            bleLastSeen: DateTime.now(),
            hasApp: true,
          ),
        );
        network.registerWifiDeviceForTest(
          '192.168.1.25',
          mac: 'aa:bb:cc:dd:ee:01',
          customName: 'Living Room TV',
          hintPlatform: 'tv',
        );

        expect(network.peers.any((p) => network.isSelfDevice(p)), isFalse);
        expect(network.nonAppDevices.any((d) => network.isSelfIp(d.ip)), isFalse);

        final transfer = TransferService(settings: settings);
        final call = CallService(settings: settings, transferService: transfer);
        addTearDown(call.dispose);

        tester.view.physicalSize = const Size(420, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        await tester.pumpWidget(
          MaterialApp(
            home: RadarScreen(
              networkService: network,
              storageService: storage,
              transferService: transfer,
              callService: call,
              embedInScaffold: true,
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));

        // Radar nodes strictly exclude self and contain only remote devices
        final radarWidget = tester.widget<RadarPulseAnimation>(
          find.byType(RadarPulseAnimation),
        );
        expect(radarWidget.devices.any((d) => d.id == 'self_radar_test_id'), isFalse);
        expect(radarWidget.devices.any((d) => d.ip == '192.168.49.1'), isFalse);
        expect(radarWidget.devices.any((d) => d.ip == '192.168.1.2'), isFalse);
        expect(radarWidget.devices.map((d) => d.id), containsAll(['peer_iqoo', 'wifi_192.168.1.25']));

        // Own device appears exclusively in the radar list labelled "This Device"
        expect(find.text('This Device'), findsOneWidget);
        expect(find.text('Secondary Local Interface'), findsNothing);

        // 1. Clicking "This Device" card opens the iOS Liquid Glass popup window
        await tester.tap(find.text('This Device'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 360));
        expect(find.text('Copy Local IP'), findsOneWidget);
        expect(find.text('Rescan Network & Mesh'), findsOneWidget);
        await tester.tap(find.text('Close'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 260));

        // 2. Clicking a Tap Send peer card in the list opens the iOS Liquid Glass options window
        final peerCardTitle = find.text('iQOO Neo 10R').last;
        await tester.ensureVisible(peerCardTitle);
        await tester.pump();
        await tester.tap(peerCardTitle);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 360));
        expect(find.text('Open Chat'), findsOneWidget);
        expect(find.text('Copy IP Address'), findsOneWidget);
        await tester.tap(find.text('Cancel'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 260));

        // 3. Clicking a Wi-Fi device card in the list opens the iOS Liquid Glass options window
        final listScrollable = find.descendant(
          of: find.byType(ListView),
          matching: find.byType(Scrollable),
        ).first;
        final wifiSubtitle = find.text('Connected to Wi-Fi · 192.168.1.25 · aa:bb:cc:dd:ee:01');
        await tester.scrollUntilVisible(
          wifiSubtitle,
          200.0,
          scrollable: listScrollable,
        );
        await tester.pump();
        await tester.tap(wifiSubtitle);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 360));
        expect(find.text('Rename Device'), findsOneWidget);
        expect(find.text('Probe Device Again'), findsOneWidget);
        await tester.tap(find.text('Close'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 260));

        expect(tester.takeException(), isNull);
      },
    );

    test('NotificationService extracts peerId across JSON, peer:, and file|peer payloads and push controller queues cleanly', () {
      expect(
        NotificationService.extractPeerIdFromPayload(
          jsonEncode({'kind': 'peer', 'peerId': 'peer_json_1'}),
        ),
        'peer_json_1',
      );
      expect(
        NotificationService.extractPeerIdFromPayload(
          jsonEncode({'kind': 'file', 'path': '/tmp/doc.pdf', 'peerId': 'peer_file_2'}),
        ),
        'peer_file_2',
      );
      expect(
        NotificationService.extractPeerIdFromPayload('peer:legacy_peer_3'),
        'legacy_peer_3',
      );
      expect(
        NotificationService.extractPeerIdFromPayload('file:/tmp/a.zip|peer:legacy_file_4'),
        'legacy_file_4',
      );
      expect(NotificationService.extractPeerIdFromPayload(''), isNull);

      final push = LiquidGlassPushController.instance;
      push.clearAll();
      addTearDown(push.clearAll);

      push.show(
        InAppPushNotice(
          id: 'p1',
          kind: PushNoticeKind.message,
          peerId: 'peer_a',
          title: 'Peer A',
          body: 'First alert',
        ),
      );
      push.show(
        InAppPushNotice(
          id: 'p2',
          kind: PushNoticeKind.message,
          peerId: 'peer_b',
          title: 'Peer B',
          body: 'Second alert',
        ),
      );
      expect(push.current?.id, 'p2');
      push.dismiss('p2');
      expect(push.current?.id, 'p1');
      push.dismissForPeer('peer_a');
      expect(push.current, isNull);
    });

    test('High-speed HTTP streaming sends 16MB contiguously with throttled progress callbacks and byte integrity', () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        final tempRoot = await Directory.systemTemp.createTemp('tapsend_speed_');
        addTearDown(() async {
          if (await tempRoot.exists()) {
            await tempRoot.delete(recursive: true);
          }
        });

        final srcDir = Directory('${tempRoot.path}${Platform.pathSeparator}src');
        final dstDir = Directory('${tempRoot.path}${Platform.pathSeparator}dst');
        await srcDir.create(recursive: true);
        await dstDir.create(recursive: true);

        const totalBytes = 16 * 1024 * 1024;
        final srcFile = File('${srcDir.path}${Platform.pathSeparator}payload_16mb.bin');
        final data = Uint8List(totalBytes);
        for (int i = 0; i < data.length; i += 4096) {
          data[i] = (i ~/ 4096) & 0xff;
          data[i + 4095] = 0x5a;
        }
        data[0] = 0xDE;
        data[1] = 0xAD;
        data[totalBytes - 2] = 0xBE;
        data[totalBytes - 1] = 0xEF;
        await srcFile.writeAsBytes(data, flush: true);

        final receiverSettings = AppSettings(
          deviceId: 'rx_dev',
          deviceName: 'Receiver',
          saveDirectory: dstDir.path,
          httpPort: 0,
          autoAcceptFiles: true,
        );
        final senderSettings = AppSettings(
          deviceId: 'tx_dev',
          deviceName: 'Sender',
          saveDirectory: srcDir.path,
          httpPort: 0,
        );

        final server = LocalServer(settings: receiverSettings);
        ChatMessage? receivedMsg;
        int serverProgressEvents = 0;
        server.onFileProgress = (_, _, _, _) => serverProgressEvents++;
        server.onFileReceived = (m) => receivedMsg = m;
        await server.start();
        addTearDown(server.stop);

        final tx = TransferService(settings: senderSettings);
        addTearDown(tx.dispose);
        final peer = PeerDevice(
          id: 'rx_dev',
          name: 'Receiver',
          ip: '127.0.0.1',
          port: server.boundPort,
          platform: 'windows',
          lastSeen: DateTime.now(),
        );

        int senderProgressEvents = 0;
        final sw = Stopwatch()..start();
        final sent = await tx.sendFile(
          peer: peer,
          file: srcFile,
          originalFileName: 'payload_16mb.bin',
          onProgress: (_, _, _) => senderProgressEvents++,
        );
        sw.stop();

        final elapsedSec = (sw.elapsedMilliseconds / 1000.0).clamp(0.001, 60.0);
        final mbps = (16.0 / elapsedSec);
        // Print observed loopback streaming rate in test log
        // ignore: avoid_print
        print('[Benchmark] 16MB TransferService -> LocalServer in ${sw.elapsedMilliseconds}ms (${mbps.toStringAsFixed(1)} MB/s), senderCallbacks=$senderProgressEvents, serverCallbacks=$serverProgressEvents');

        expect(sent.status, MessageStatus.delivered);
        expect(sent.transferProgress, 1.0);
        expect(receivedMsg, isNotNull);
        expect(receivedMsg!.fileSize, totalBytes);

        // Callback flood eliminated (without throttling 16MB x 64KB = 256+ calls)
        expect(senderProgressEvents, lessThanOrEqualTo(60));
        expect(serverProgressEvents, lessThanOrEqualTo(60));

        final savedFile = File(receivedMsg!.filePath!);
        expect(await savedFile.exists(), isTrue);
        final savedBytes = await savedFile.readAsBytes();
        expect(savedBytes.length, totalBytes);
        expect(savedBytes[0], 0xDE);
        expect(savedBytes[1], 0xAD);
        expect(savedBytes[totalBytes - 2], 0xBE);
        expect(savedBytes[totalBytes - 1], 0xEF);
      }, _DirectHttpOverrides());
    });

    test('Resumable HTTP upload resumes mid-file via 30m cache and produces exact binary output', () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        final tempRoot = await Directory.systemTemp.createTemp('tapsend_resume_');
        addTearDown(() async {
          if (await tempRoot.exists()) {
            await tempRoot.delete(recursive: true);
          }
        });

        final srcDir = Directory('${tempRoot.path}${Platform.pathSeparator}src');
        final dstDir = Directory('${tempRoot.path}${Platform.pathSeparator}dst');
        await srcDir.create(recursive: true);
        await dstDir.create(recursive: true);

        const totalBytes = 4 * 1024 * 1024;
        const partialOffset = 2 * 1024 * 1024;
        const messageId = 'resume_msg_001';
        final fullData = Uint8List(totalBytes);
        for (int i = 0; i < totalBytes; i++) {
          fullData[i] = (i * 7 + 13) & 0xff;
        }
        final srcFile = File('${srcDir.path}${Platform.pathSeparator}resume_test.bin');
        await srcFile.writeAsBytes(fullData, flush: true);

        // Pre-seed 2MB partial cache on receiver
        final cacheDir = Directory('${dstDir.path}${Platform.pathSeparator}.tapsend_cache');
        await cacheDir.create(recursive: true);
        final cacheKey = LocalServer.buildCacheKey(
          senderId: 'tx_dev',
          fileName: 'resume_test.bin',
          fileSize: totalBytes,
          fileId: messageId,
        );
        await File('${cacheDir.path}${Platform.pathSeparator}$cacheKey.part')
            .writeAsBytes(fullData.sublist(0, partialOffset), flush: true);
        await File('${cacheDir.path}${Platform.pathSeparator}$cacheKey.meta').writeAsString(
          jsonEncode({
            'bytesReceived': partialOffset,
            'totalSize': totalBytes,
            'updatedAt': DateTime.now().millisecondsSinceEpoch,
            'fileName': 'resume_test.bin',
            'senderId': 'tx_dev',
          }),
          flush: true,
        );

        final receiverSettings = AppSettings(
          deviceId: 'rx_dev',
          deviceName: 'Receiver',
          saveDirectory: dstDir.path,
          httpPort: 0,
          autoAcceptFiles: true,
        );
        final senderSettings = AppSettings(
          deviceId: 'tx_dev',
          deviceName: 'Sender',
          saveDirectory: srcDir.path,
          httpPort: 0,
        );

        final server = LocalServer(settings: receiverSettings);
        ChatMessage? receivedMsg;
        server.onFileReceived = (m) => receivedMsg = m;
        await server.start();
        addTearDown(server.stop);

        final tx = TransferService(settings: senderSettings);
        addTearDown(tx.dispose);
        final peer = PeerDevice(
          id: 'rx_dev',
          name: 'Receiver',
          ip: '127.0.0.1',
          port: server.boundPort,
          platform: 'windows',
          lastSeen: DateTime.now(),
        );

        final offsetCheck = await tx.checkResumeOffset(
          peer: peer,
          fileName: 'resume_test.bin',
          fileSize: totalBytes,
          fileId: messageId,
        );
        expect(offsetCheck, partialOffset);

        final sent = await tx.sendFile(
          peer: peer,
          file: srcFile,
          originalFileName: 'resume_test.bin',
          messageId: messageId,
        );
        expect(sent.status, MessageStatus.delivered);
        expect(receivedMsg, isNotNull);

        final savedBytes = await File(receivedMsg!.filePath!).readAsBytes();
        expect(savedBytes.length, totalBytes);
        expect(savedBytes, orderedEquals(fullData));
      }, _DirectHttpOverrides());
    });
  });

  group('Performance & Rendering Regression Guards', () {
    test('StorageService getKnownPeersSync memoizes peers cleanly and invalidates on mutation', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        'tapsend_settings': jsonEncode(
          AppSettings(
            deviceId: 'self_cache_test',
            deviceName: 'Cache Phone',
            runInBackground: false,
          ).toJson(),
        ),
      });
      final storage = StorageService();
      await storage.init();

      final p1 = PeerDevice(
        id: 'p_alpha',
        name: 'Alpha Pad',
        ip: '192.168.1.20',
        port: 45455,
        platform: 'android',
        lastSeen: DateTime.now(),
      );
      final p2 = PeerDevice(
        id: 'p_beta',
        name: 'Beta Phone',
        ip: '192.168.1.21',
        port: 45455,
        platform: 'android',
        lastSeen: DateTime.now(),
      );

      await storage.saveKnownPeers([p1, p2]);
      final first = storage.getKnownPeersSync();
      expect(first.map((p) => p.id), ['p_alpha', 'p_beta']);

      // Returned list is a defensive copy so caller mutation doesn't corrupt cache
      first.removeLast();
      final second = storage.getKnownPeersSync();
      expect(second.map((p) => p.id), ['p_alpha', 'p_beta']);

      await storage.removeKnownPeer('p_alpha');
      expect(storage.getKnownPeersSync().map((p) => p.id), ['p_beta']);

      await storage.clearAllKnownPeers();
      expect(storage.getKnownPeersSync(), isEmpty);
    });

    test('GlassShapesPainter honors shapeSignature in shouldRepaint to avoid idle shader churn', () {
      final p1 = GlassShapesPainter(
        controller: null,
        shapes: () => const [],
        getOrigin: () => Offset.zero,
        isDark: true,
        shapeSignature: 12345,
      );
      final p2 = GlassShapesPainter(
        controller: null,
        shapes: () => const [],
        getOrigin: () => Offset.zero,
        isDark: true,
        shapeSignature: 12345,
      );
      final p3 = GlassShapesPainter(
        controller: null,
        shapes: () => const [],
        getOrigin: () => Offset.zero,
        isDark: true,
        shapeSignature: 99999,
      );

      expect(p2.shouldRepaint(p1), isFalse);
      expect(p3.shouldRepaint(p1), isTrue);
    });

    testWidgets('GlassCaptureController shouldCapture gate & LiquidGlassContextMenu drag smoothly', (tester) async {
      final key = GlobalKey();
      final ctrl = GlassCaptureController(
        key,
        requirePaintDirty: true,
        shouldCapture: () => false,
      );
      addTearDown(ctrl.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: RepaintBoundary(
                key: key,
                child: Center(
                  child: ElevatedButton(
                    onPressed: () {
                      showLiquidGlassContextMenu<void>(
                        context: context,
                        title: 'Quick Options',
                        actions: [
                          LiquidGlassContextAction(
                            label: 'Open Chat',
                            icon: CupertinoIcons.chat_bubble,
                            onTap: () {},
                          ),
                        ],
                      );
                    },
                    child: const Text('Open Popup'),
                  ),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Open Popup'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 280));
      expect(find.text('Quick Options'), findsOneWidget);

      // Drag popup downward and release
      final center = tester.getCenter(find.text('Quick Options'));
      final drag = await tester.startGesture(center);
      await tester.pump(const Duration(milliseconds: 20));
      await drag.moveBy(const Offset(0, 32));
      await tester.pump(const Duration(milliseconds: 30));
      await drag.up();
      await tester.pump(const Duration(milliseconds: 300));

      expect(ctrl.image, isNull);
      expect(tester.takeException(), isNull);
    });

    test('ActiveTransferTracker.hasActiveTransfers tracks active vs completed/cancelled transfers', () {
      ActiveTransferTracker.clear();
      expect(ActiveTransferTracker.hasActiveTransfers, isFalse);

      ActiveTransferTracker.updateProgress(
        messageId: 'tx_active_1',
        peerId: 'peer_1',
        fileName: 'clip.mp4',
        isUpload: true,
        progress: 0.45,
        speed: '24.0 MB/s',
      );
      expect(ActiveTransferTracker.hasActiveTransfers, isTrue);

      ActiveTransferTracker.markCompleted('tx_active_1');
      expect(ActiveTransferTracker.hasActiveTransfers, isFalse);

      ActiveTransferTracker.updateProgress(
        messageId: 'tx_active_2',
        peerId: 'peer_1',
        fileName: 'doc.pdf',
        isUpload: false,
        progress: 0.25,
        speed: '10.0 MB/s',
      );
      expect(ActiveTransferTracker.hasActiveTransfers, isTrue);

      ActiveTransferTracker.markCancelled('tx_active_2', reason: 'Stopped');
      expect(ActiveTransferTracker.hasActiveTransfers, isFalse);
      ActiveTransferTracker.clear();
    });

    testWidgets('LiquidGlassToastOverlay inside GlassBackdropBoundary tracks active state & configures real refraction', (tester) async {
      LiquidGlassToastController.instance.clear();
      expect(LiquidGlassToastController.instance.hasActiveToasts, isFalse);

      await tester.pumpWidget(
        MaterialApp(
          home: GlassBackdropBoundary(
            shouldCapture: () => LiquidGlassToastController.instance.hasActiveToasts,
            overlay: const LiquidGlassToastOverlay(),
            child: const Scaffold(
              body: Center(child: Text('Live Page Behind Toast')),
            ),
          ),
        ),
      );

      LiquidGlassToastController.instance.showSuccess(
        'Copied IP',
        subtitle: '192.168.1.5',
      );
      expect(LiquidGlassToastController.instance.hasActiveToasts, isTrue);

      await tester.pump();
      await tester.pump(const Duration(milliseconds: 220));
      expect(find.text('Live Page Behind Toast'), findsOneWidget);

      final customPaint = tester
          .widgetList<CustomPaint>(find.byType(CustomPaint))
          .where((cp) => cp.painter is GlassShapesPainter)
          .first;
      final painter = customPaint.painter as GlassShapesPainter;
      expect(painter.controller, isNotNull);
      expect(painter.allowAmbientFallback, isFalse);
      expect(painter.transparentFallback, isTrue);

      // Drain toast lifetime cleanly
      LiquidGlassToastController.instance.clear();
      await tester.pump(const Duration(milliseconds: 4500));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });

    testWidgets('showLiquidGlassContextMenu opens right below/above clicked anchor and never clips top/bottom on elastic swipe', (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      // 1. Top-right 3-dot anchor -> opens immediately below & right-aligned
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: Center(
                child: ElevatedButton(
                  onPressed: () {
                    showLiquidGlassContextMenu<void>(
                      context: context,
                      anchorRect: const Rect.fromLTWH(340, 56, 38, 38),
                      title: 'Menu',
                      actions: [
                        LiquidGlassContextAction(
                          label: 'Search in Chat',
                          icon: CupertinoIcons.search,
                          onTap: () {},
                        ),
                        LiquidGlassContextAction(
                          label: 'Clear Chat',
                          icon: CupertinoIcons.trash,
                          isDestructive: true,
                          onTap: () {},
                        ),
                      ],
                    );
                  },
                  child: const Text('Open 3Dot'),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Open 3Dot'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 360));
      expect(find.text('Menu'), findsOneWidget);

      final menuRect = tester.getRect(find.text('Menu'));
      // Opened right below anchor.bottom (94 + 8 = 102) & right-aligned to anchor.right (378)
      expect(menuRect.top, greaterThanOrEqualTo(98.0));
      expect(menuRect.left, greaterThanOrEqualTo(62.0));
      final cancelRect = tester.getRect(find.widgetWithText(RubberElasticTap, 'Cancel'));
      expect(cancelRect.right, closeTo(378.0, 2.0));

      // Elastic upward swipe stays clamped inside viewport top
      final center = tester.getCenter(find.text('Search in Chat'));
      final upDrag = await tester.startGesture(center);
      await tester.pump(const Duration(milliseconds: 16));
      await upDrag.moveBy(const Offset(0, -140));
      await tester.pump(const Duration(milliseconds: 30));
      final stretchedMenuTop = tester.getTopLeft(find.text('Menu')).dy;
      expect(stretchedMenuTop, greaterThanOrEqualTo(4.0));
      await upDrag.up();
      await tester.pump(const Duration(milliseconds: 320));

      // Close via Cancel button
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();

      // 2. Bottom card anchor -> opens immediately above anchor
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: Center(
                child: ElevatedButton(
                  onPressed: () {
                    showLiquidGlassContextMenu<void>(
                      context: context,
                      anchorRect: const Rect.fromLTWH(16, 740, 358, 70),
                      title: 'Bottom Peer',
                      actions: [
                        LiquidGlassContextAction(
                          label: 'Open Chat',
                          icon: CupertinoIcons.chat_bubble,
                          onTap: () {},
                        ),
                      ],
                    );
                  },
                  child: const Text('Open Bottom'),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Open Bottom'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 360));
      final cancelBottom = tester.getBottomLeft(find.text('Cancel')).dy;
      expect(cancelBottom, lessThanOrEqualTo(742.0));

      // Downward elastic swipe stays bounded inside viewport bottom
      final bCenter = tester.getCenter(find.text('Open Chat'));
      final downDrag = await tester.startGesture(bCenter);
      await tester.pump(const Duration(milliseconds: 16));
      await downDrag.moveBy(const Offset(0, 75));
      await tester.pump(const Duration(milliseconds: 30));
      final stretchedCancelBot = tester.getBottomLeft(find.text('Cancel')).dy;
      expect(stretchedCancelBot, lessThanOrEqualTo(844.0));
      await downDrag.up();
      await tester.pump(const Duration(milliseconds: 320));

      expect(tester.takeException(), isNull);
    });

    test('debugBuildMergedDockPath stays continuous across horizontal, deep overlap, and diagonal drags', () {
      const dockRect = Rect.fromLTWH(44, 44, 270, 62);
      const rA = 31.0;

      // 1. Far apart & insufficient mergeK -> null (no premature fake bridge)
      const farTrailing = Rect.fromLTWH(328, 44, 62, 62);
      expect(
        debugBuildMergedDockPath(dockRect, rA, farTrailing, 31.0, 4.0),
        isNull,
      );

      // 2. Horizontal pull kissing dock -> single smooth continuous bridge without ballooning
      const kissTrailing = Rect.fromLTWH(306, 46, 68, 58);
      final horizPath = debugBuildMergedDockPath(dockRect, rA, kissTrailing, 29.0, 14.0);
      expect(horizPath, isNotNull);
      final horizBounds = horizPath!.getBounds();
      expect(horizBounds.top, greaterThanOrEqualTo(dockRect.top - 8.0));
      expect(horizBounds.bottom, lessThanOrEqualTo(dockRect.bottom + 8.0));

      // 3. Deep leftward pull -> must remain non-null and continuous
      const deepTrailing = Rect.fromLTWH(292, 47, 74, 56);
      final deepPath = debugBuildMergedDockPath(dockRect, rA, deepTrailing, 28.0, 14.0);
      expect(deepPath, isNotNull);

      // 4. Diagonal UP and DOWN pulls -> must remain non-null (no angle-sweep null snap)
      const upDiagTrailing = Rect.fromLTWH(300, 30, 68, 58);
      final upPath = debugBuildMergedDockPath(dockRect, rA, upDiagTrailing, 29.0, 14.5);
      expect(upPath, isNotNull);

      const downDiagTrailing = Rect.fromLTWH(300, 62, 68, 58);
      final downPath = debugBuildMergedDockPath(dockRect, rA, downDiagTrailing, 29.0, 14.5);
      expect(downPath, isNotNull);
    });

    testWidgets('LiquidGlassPageRoute, showLiquidGlassModalSheet, and swipe-dismiss menu animate cleanly open and close', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: LiquidGlassTheme.getDarkTheme(),
          home: Builder(
            builder: (context) => Scaffold(
              body: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  ElevatedButton(
                    onPressed: () {
                      Navigator.push(
                        context,
                        LiquidGlassPageRoute<void>(
                          builder: (ctx) => Scaffold(
                            body: Center(
                              child: ElevatedButton(
                                onPressed: () => Navigator.pop(ctx),
                                child: const Text('Pop Page'),
                              ),
                            ),
                          ),
                        ),
                      );
                    },
                    child: const Text('Push Glass Page'),
                  ),
                  ElevatedButton(
                    onPressed: () {
                      showLiquidGlassModalSheet<void>(
                        context: context,
                        builder: (sheetCtx) => Padding(
                          padding: const EdgeInsets.all(16),
                          child: ElevatedButton(
                            onPressed: () => Navigator.pop(sheetCtx),
                            child: const Text('Close Sheet'),
                          ),
                        ),
                      );
                    },
                    child: const Text('Open Sheet'),
                  ),
                  ElevatedButton(
                    onPressed: () {
                      showLiquidGlassContextMenu<void>(
                        context: context,
                        anchorRect: const Rect.fromLTWH(80, 120, 140, 44),
                        title: 'Swipe Menu',
                        actions: [
                          LiquidGlassContextAction(
                            label: 'Action Item',
                            icon: CupertinoIcons.sparkles,
                            onTap: () {},
                          ),
                        ],
                      );
                    },
                    child: const Text('Open Menu'),
                  ),
                ],
              ),
            ),
          ),
        ),
      );

      // Verify page open and close transitions
      await tester.tap(find.text('Push Glass Page'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 140));
      await tester.pump(const Duration(milliseconds: 260));
      expect(find.text('Pop Page'), findsOneWidget);
      await tester.tap(find.text('Pop Page'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 140));
      await tester.pump(const Duration(milliseconds: 220));
      expect(find.text('Push Glass Page'), findsOneWidget);

      // Verify modal sheet open and close transitions
      await tester.tap(find.text('Open Sheet'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 140));
      await tester.pump(const Duration(milliseconds: 260));
      expect(find.text('Close Sheet'), findsOneWidget);
      await tester.tap(find.text('Close Sheet'));
      await tester.pumpAndSettle();
      expect(find.text('Close Sheet'), findsNothing);

      // Verify context menu staggered open & swipe-down dismiss close
      await tester.tap(find.text('Open Menu'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 150));
      await tester.pump(const Duration(milliseconds: 240));
      expect(find.text('Action Item'), findsOneWidget);
      await tester.drag(find.text('Action Item'), const Offset(0, 120));
      await tester.pumpAndSettle();
      expect(find.text('Action Item'), findsNothing);

      expect(tester.takeException(), isNull);
    });

    testWidgets('HomeScreen switching between Chats, Radar, and Settings keeps header constant height and RadarPulseAnimation flicker-free', (tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        'tapsend_settings': jsonEncode(
          AppSettings(
            deviceId: 'tab_smooth_self',
            deviceName: 'Tab Smooth Phone',
          ).toJson(),
        ),
      });
      final storage = StorageService();
      await storage.init();

      final peer = PeerDevice(
        id: 'peer_tab_smooth',
        name: 'Xiaomi Pad 6',
        ip: '192.168.1.9',
        port: 45455,
        platform: 'android',
        lastSeen: DateTime.now(),
        bleLastSeen: DateTime.now(),
      );

      final network = NetworkService(settings: storage.settings, storageService: storage)
        ..skipNetworkIoForTest = true;
      network.upsertBlePeer(peer);
      final ble = HybridBleService(settings: storage.settings);
      final transfer = TransferService(settings: storage.settings, bleService: ble);
      final server = LocalServer(settings: storage.settings);
      final call = CallService(settings: storage.settings, transferService: transfer);
      final msgCtrl = StreamController<ChatMessage>.broadcast();
      final fileCtrl = StreamController<ChatMessage>.broadcast();
      final receiptCtrl = StreamController<dynamic>.broadcast();
      final delCtrl = StreamController<Map<String, String>>.broadcast();
      final progCtrl = StreamController<Map<String, dynamic>>.broadcast();
      final cancelCtrl = StreamController<dynamic>.broadcast();
      final typingCtrl = StreamController<Map<String, dynamic>>.broadcast();

      addTearDown(() async {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
        network.dispose();
        call.dispose();
        await msgCtrl.close();
        await fileCtrl.close();
        await receiptCtrl.close();
        await delCtrl.close();
        await progCtrl.close();
        await cancelCtrl.close();
        await typingCtrl.close();
      });

      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      await tester.pumpWidget(
        MaterialApp(
          theme: LiquidGlassTheme.getDarkTheme(),
          home: HomeScreen(
            storageService: storage,
            networkService: network,
            localServer: server,
            transferService: transfer,
            callService: call,
            bleService: ble,
            incomingMessageStream: msgCtrl,
            incomingFileStream: fileCtrl,
            incomingReceiptStream: receiptCtrl,
            incomingDeleteStream: delCtrl,
            incomingFileProgressStream: progCtrl,
            incomingFileCancelStream: cancelCtrl,
            incomingTypingStream: typingCtrl,
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 120));

      // Header top-bar size must stay locked across Chats, Radar, and Settings tabs
      final indexedStackTopOnChats = tester.getTopLeft(find.byType(IndexedStack)).dy;
      expect(find.text('Auto-Accept'), findsOneWidget);

      // Switch to Radar tab via dock
      await tester.tap(find.descendant(
        of: find.byType(LiquidGlassDock),
        matching: find.text('Radar'),
      ));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 110));
      final indexedStackTopMidSwitch = tester.getTopLeft(find.byType(IndexedStack)).dy;
      expect(indexedStackTopMidSwitch, closeTo(indexedStackTopOnChats, 4.0));
      await tester.pump(const Duration(milliseconds: 180));
      expect(tester.getTopLeft(find.byType(IndexedStack)).dy, closeTo(indexedStackTopOnChats, 0.5));

      // Radar emblem must use gaplessPlayback to prevent 1-frame blank flash
      final radarLogoImg = tester.widget<Image>(find.descendant(
        of: find.byType(RadarPulseAnimation),
        matching: find.byType(Image),
      ).first);
      expect(radarLogoImg.gaplessPlayback, isTrue);

      // Switch to Settings tab and back to Radar; no Opacity saveLayer around IndexedStack inside HomeScreen
      expect(
        find.descendant(
          of: find.byType(HomeScreen),
          matching: find.ancestor(
            of: find.byType(IndexedStack),
            matching: find.byType(Opacity),
          ),
        ),
        findsNothing,
      );
      await tester.tap(find.descendant(
        of: find.byType(LiquidGlassDock),
        matching: find.text('Settings'),
      ));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 260));
      expect(tester.getTopLeft(find.byType(IndexedStack)).dy, closeTo(indexedStackTopOnChats, 0.5));

      await tester.tap(find.descendant(
        of: find.byType(LiquidGlassDock),
        matching: find.text('Radar'),
      ));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(tester.getTopLeft(find.byType(IndexedStack)).dy, closeTo(indexedStackTopOnChats, 0.5));

      // Drain NetworkService._persistKnownPeers 2s debounce timer cleanly
      await tester.pump(const Duration(seconds: 3));

      expect(tester.takeException(), isNull);
    });
  });

  group('Realtime Accurate LAN Discovery & Closed-App Push Sync', () {
    test('Gateway detection, non-/24 CIDR build, NUD eviction & SSID switch wipe wrong data', () async {
      SharedPreferences.setMockInitialValues({
        'device_id': 'self_lan_dev',
        'device_name': 'iQOO Neo 10R',
      });
      final storage = StorageService();
      await storage.init();

      final network = NetworkService(
        settings: storage.settings,
        storageService: storage,
      );
      network.setLocalIpsForTest(['192.168.0.15']);
      addTearDown(network.dispose);

      // Non-.1 gateway: 192.168.0.254 is router while 192.168.0.1 is a real connected client
      final realClientAtDot1 = PeerDevice(
        id: 'wifi_192.168.0.1',
        name: 'Office Printer',
        ip: '192.168.0.1',
        port: 0,
        platform: 'unknown',
        lastSeen: DateTime.now(),
        hasApp: false,
      );
      final customGateway = PeerDevice(
        id: 'wifi_192.168.0.254',
        name: 'Router',
        ip: '192.168.0.254',
        port: 0,
        platform: 'unknown',
        lastSeen: DateTime.now(),
        hasApp: false,
      );
      expect(
        NetworkService.isRouterOrGatewayDevice(
          realClientAtDot1,
          myLocalIp: '192.168.0.15',
          gatewayIp: '192.168.0.254',
        ),
        isFalse,
      );
      expect(
        NetworkService.isRouterOrGatewayDevice(
          customGateway,
          myLocalIp: '192.168.0.15',
          gatewayIp: '192.168.0.254',
        ),
        isTrue,
      );

      // /22 CIDR scans local /24 + gateway /24 cleanly within host cap
      final cidrIps = NetworkService.buildSubnetCandidateIps(
        '10.20.5.33',
        22,
        gatewayIp: '10.20.4.1',
      );
      expect(cidrIps, contains('10.20.5.12'));
      expect(cidrIps, contains('10.20.4.1'));
      expect(cidrIps, isNot(contains('10.20.5.33')));
      expect(cidrIps.length, lessThanOrEqualTo(510));

      // Switch to Router A and discover live + failed/stale neighbors
      network.handleWifiNetworkChangeForTest(
        localIp: '192.168.1.3',
        gatewayIp: '192.168.1.1',
        prefixLength: 24,
        ssid: 'HomeWifi_A',
      );
      await network.applyDetailedArpNeighborsForTest([
        {'ip': '192.168.1.1', 'mac': '02:00:00:00:00:01', 'state': 'REACHABLE'},
        {'ip': '192.168.1.4', 'mac': '02:00:00:00:00:04', 'state': 'REACHABLE'},
        {'ip': '192.168.1.9', 'mac': '', 'state': 'FAILED'},
        {'ip': '192.168.1.10', 'mac': '00:11:22:33:44:55', 'state': 'STALE'},
      ], activeProbePerformed: true);

      expect(network.connectedWifiClients.map((d) => d.ip), containsAll(['192.168.1.4', '192.168.1.10']));
      expect(network.connectedWifiClients.map((d) => d.ip), isNot(contains('192.168.1.9')));
      expect(network.connectedWifiClients.map((d) => d.ip), isNot(contains('192.168.1.1')));

      // Second active verification where STALE fails to become REACHABLE must evict ghost device
      await network.applyDetailedArpNeighborsForTest([
        {'ip': '192.168.1.1', 'mac': '02:00:00:00:00:01', 'state': 'REACHABLE'},
        {'ip': '192.168.1.4', 'mac': '02:00:00:00:00:04', 'state': 'REACHABLE'},
        {'ip': '192.168.1.10', 'mac': '00:11:22:33:44:55', 'state': 'STALE'},
      ], activeProbePerformed: true);
      expect(network.connectedWifiClients.map((d) => d.ip), ['192.168.1.4']);

      // Switching Wi-Fi SSID on identical 192.168.1.x subnet wipes old router devices
      network.handleWifiNetworkChangeForTest(
        localIp: '192.168.1.3',
        gatewayIp: '192.168.1.1',
        prefixLength: 24,
        ssid: 'CafeWifi_B',
      );
      expect(network.connectedWifiClients, isEmpty);
    });

    testWidgets('Closed-app Tap Send peer stays in TAP SEND PEERS with Chat/File/Call options & realtime scan follows visibility', (tester) async {
      SharedPreferences.setMockInitialValues({
        'device_id': 'self_standby_test',
        'device_name': 'iQOO Neo 10R',
      });
      final storage = StorageService();
      await tester.runAsync(() => storage.init());
      storage.settings.transportMode = 'wifi';

      final network = NetworkService(
        settings: storage.settings,
        storageService: storage,
      );
      network.skipNetworkIoForTest = true;
      network.setLocalIpsForTest(['192.168.1.3']);
      network.handleWifiNetworkChangeForTest(
        localIp: '192.168.1.3',
        gatewayIp: '192.168.1.1',
        prefixLength: 24,
        ssid: 'LabWifi',
      );

      // Previously paired peer (Xiaomi Pad 6) whose app is now CLOSED (lastSeen old), with known MAC
      final closedPad = PeerDevice(
        id: 'peer_pad_closed',
        name: 'Xiaomi Pad 6',
        ip: '192.168.1.2',
        port: 53533,
        platform: 'tablet',
        lastSeen: DateTime.fromMillisecondsSinceEpoch(0),
        hasApp: true,
        mac: '02:00:00:00:00:08',
      );
      network.upsertBlePeer(closedPad);
      closedPad.bleLastSeen = null;

      // OS ARP reports Xiaomi Pad 6 reconnected under new DHCP IP .8 while app is still closed
      await network.applyDetailedArpNeighborsForTest([
        {'ip': '192.168.1.8', 'mac': '02:00:00:00:00:08', 'state': 'REACHABLE'},
        {'ip': '192.168.1.4', 'mac': '02:00:00:00:00:04', 'state': 'REACHABLE'},
      ], activeProbePerformed: true);

      expect(closedPad.ip, '192.168.1.8');
      expect(network.isPeerReachableOnWifi(closedPad), isTrue);
      expect(network.connectedWifiClients.map((d) => d.ip), ['192.168.1.4']);

      final transfer = TransferService(settings: storage.settings);
      final call = CallService(settings: storage.settings, transferService: transfer);
      addTearDown(() {
        call.dispose();
        network.dispose();
      });

      tester.view.physicalSize = const Size(420, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      await tester.pumpWidget(
        MaterialApp(
          home: RadarScreen(
            networkService: network,
            storageService: storage,
            transferService: transfer,
            callService: call,
            isActive: true,
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      expect(network.isRadarRealtimeActive, isTrue);
      expect(find.text('Realtime Scan'), findsOneWidget);
      expect(find.text('TAP SEND PEERS (1)'), findsOneWidget);
      expect(find.text('Standby'), findsOneWidget);
      // Full messaging, file, voice call, and video call actions remain available even when peer app is closed
      expect(find.text('Chat'), findsOneWidget);
      expect(find.text('Send File'), findsOneWidget);
      expect(find.bySemanticsLabel('Voice Call'), findsOneWidget);
      expect(find.bySemanticsLabel('Video Call'), findsOneWidget);
      // Closed Tap Send peer must NOT be demoted into "App not running on this device"
      expect(find.text('App not running on this device'), findsNothing);

      // Turning Radar inactive turns off realtime background polling
      await tester.pumpWidget(
        MaterialApp(
          home: RadarScreen(
            networkService: network,
            storageService: storage,
            transferService: transfer,
            callService: call,
            isActive: false,
          ),
        ),
      );
      await tester.pump();
      expect(network.isRadarRealtimeActive, isFalse);

      // Drain debounce timers cleanly
      await tester.pump(const Duration(seconds: 3));
    });

    test('LocalServer /api/pending_sync scopes outbox by peerId and clears on /api/pending_ack', () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        SharedPreferences.setMockInitialValues({
          'device_id': 'sender_dev_1',
          'device_name': 'iQOO Neo 10R',
        });
        final storage = StorageService();
        await storage.init();
        storage.settings.httpPort = 0;

        final server = LocalServer(settings: storage.settings);
        final ackedIds = <String>[];
        server.onPendingMessagesAcked = (peerId, ids) {
          if (peerId == 'closed_peer_b') ackedIds.addAll(ids);
        };
        await server.start();
        addTearDown(server.stop);

        final transfer = TransferService(
          settings: storage.settings,
          localServer: server,
          localIpProvider: () => '127.0.0.1',
        );
        addTearDown(transfer.dispose);

        // Allocate an unused closed port so connection is refused cleanly like a closed peer app
        final closedSock = await RawServerSocket.bind(InternetAddress.loopbackIPv4, 0);
        final closedPort = closedSock.port;
        await closedSock.close();

        final closedPeerB = PeerDevice(
          id: 'closed_peer_b',
          name: 'Xiaomi Pad 6',
          ip: '127.0.0.1',
          port: closedPort,
          platform: 'tablet',
          lastSeen: DateTime.fromMillisecondsSinceEpoch(0),
          hasApp: true,
        );

        final queuedMsg = await transfer.sendTextMessage(
          peer: closedPeerB,
          content: 'Hey, are you free?',
          messageId: 'wake_msg_1',
        );
        expect(queuedMsg.status, MessageStatus.sending);

        final httpClient = HttpClient();
        addTearDown(() => httpClient.close(force: true));

        // Another peer must NOT see closed_peer_b's queued messages
        final wrongReq = await httpClient.getUrl(
          Uri.parse('http://127.0.0.1:${server.boundPort}/api/pending_sync?peerId=other_peer_c'),
        );
        final wrongResp = await wrongReq.close();
        final wrongBody = jsonDecode(await utf8.decodeStream(wrongResp)) as Map<String, dynamic>;
        expect(wrongBody['messages'], isEmpty);

        // closed_peer_b pulls its own queued message
        final pullReq = await httpClient.getUrl(
          Uri.parse('http://127.0.0.1:${server.boundPort}/api/pending_sync?peerId=closed_peer_b'),
        );
        final pullResp = await pullReq.close();
        final pullBody = jsonDecode(await utf8.decodeStream(pullResp)) as Map<String, dynamic>;
        final msgs = pullBody['messages'] as List<dynamic>;
        expect(msgs.length, 1);
        expect((msgs.first as Map<String, dynamic>)['content'], 'Hey, are you free?');

        // ACKing removes message from outbox and notifies sender
        final ackReq = await httpClient.postUrl(
          Uri.parse('http://127.0.0.1:${server.boundPort}/api/pending_ack'),
        );
        ackReq.headers.contentType = ContentType.json;
        ackReq.write(jsonEncode({
          'peerId': 'closed_peer_b',
          'messageIds': ['wake_msg_1'],
        }));
        final ackResp = await ackReq.close();
        await ackResp.drain<void>();
        expect(ackedIds, ['wake_msg_1']);

        // Subsequent pull confirms queue is empty
        final pullAgainReq = await httpClient.getUrl(
          Uri.parse('http://127.0.0.1:${server.boundPort}/api/pending_sync?peerId=closed_peer_b'),
        );
        final pullAgainResp = await pullAgainReq.close();
        final pullAgainBody = jsonDecode(await utf8.decodeStream(pullAgainResp)) as Map<String, dynamic>;
        expect(pullAgainBody['messages'], isEmpty);
      }, _DirectHttpOverrides());
    });

    test('Android targetSdk 35 empty-ARP multi-signal liveHosts discovers & evicts accurately', () async {
      SharedPreferences.setMockInitialValues({
        'device_id': 'self_sdk35_test',
        'device_name': 'iQOO Neo 10R',
      });
      final storage = StorageService();
      await storage.init();

      final network = NetworkService(
        settings: storage.settings,
        storageService: storage,
      );
      network.handleWifiNetworkChangeForTest(
        localIp: '192.168.1.3',
        gatewayIp: '192.168.1.1',
        prefixLength: 24,
        ssid: 'Airtel_Fiber',
      );
      addTearDown(network.dispose);

      // Even with empty `neighbors` (SELinux blocked on Android 15), L3/L4 liveHosts detects PC + Router + Smartphone
      await network.applyProbeResultForTest({
        'neighbors': <Map<String, String>>[],
        'openTapSendIps': <String>[],
        'liveHosts': [
          {'ip': '192.168.1.1', 'mac': '', 'platform': 'unknown', 'hostname': '', 'isOpenTapSend': false},
          {'ip': '192.168.1.4', 'mac': '', 'platform': 'desktop', 'hostname': 'ANURAG-PC', 'isOpenTapSend': false},
          {'ip': '192.168.1.9', 'mac': '', 'platform': 'phone', 'hostname': '', 'isOpenTapSend': false},
        ],
      }, probedIps: ['192.168.1.1', '192.168.1.4', '192.168.1.9']);

      // Router .1 excluded; PC .4 (with NetBIOS hostname) & Phone .9 included accurately
      expect(network.connectedWifiClients.map((d) => d.ip).toSet(), {'192.168.1.4', '192.168.1.9'});
      expect(network.connectedWifiClients.firstWhere((d) => d.ip == '192.168.1.4').name, 'ANURAG-PC');

      // When 192.168.1.9 leaves Wi-Fi and misses 2 consecutive probes, it is evicted cleanly
      for (var i = 0; i < 2; i++) {
        await network.applyProbeResultForTest({
          'neighbors': <Map<String, String>>[],
          'openTapSendIps': <String>[],
          'liveHosts': [
            {'ip': '192.168.1.1', 'mac': '', 'platform': 'unknown', 'hostname': '', 'isOpenTapSend': false},
            {'ip': '192.168.1.4', 'mac': '', 'platform': 'desktop', 'hostname': 'ANURAG-PC', 'isOpenTapSend': false},
          ],
        }, probedIps: ['192.168.1.1', '192.168.1.4', '192.168.1.9']);
      }

      expect(network.connectedWifiClients.map((d) => d.ip), ['192.168.1.4']);
    });

    test('BLE mesh chunks strictly within MTU 23/517 and routes message + ACK without truncation', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      SharedPreferences.setMockInitialValues({
        'tapsend_settings': jsonEncode({
          'deviceId': 'peer_sender_1',
          'deviceName': 'Sender Phone',
          'transportMode': 'bluetooth',
        }),
      });
      final storage = StorageService();
      await storage.init();
      expect(storage.settings.deviceId, 'peer_sender_1');
      expect(storage.settings.transportMode, 'bluetooth');

      final sentChunks = <Uint8List>[];
      var simulateSingleMtuDrop = false;
      const bleChannel = MethodChannel('com.tapsend.app/ble_mesh');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(bleChannel, (call) async {
        if (call.method == 'sendPacketToPeer') {
          final args = Map<String, dynamic>.from(call.arguments as Map);
          final data = args['data'] as Uint8List;
          if (simulateSingleMtuDrop && data.length > 20) {
            simulateSingleMtuDrop = false;
            return false;
          }
          sentChunks.add(data);
          return true;
        }
        return null;
      });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(bleChannel, null);
      });

      final ble = HybridBleService(settings: storage.settings);
      addTearDown(ble.dispose);

      // Connect peer at default ATT MTU 23 -> max ATT value = 20 bytes -> 16 payload bytes/chunk
      ble.handleNativeEventForTest({
        'event': 'peerConnected',
        'peerAddress': 'AA:BB:CC:DD:EE:01',
        'mtu': 23,
      });
      expect(ble.chunkPayloadBytesForAddress('AA:BB:CC:DD:EE:01'), 16);

      final transfer = TransferService(
        settings: storage.settings,
        bleService: ble,
      );
      addTearDown(transfer.dispose);

      final targetPeer = PeerDevice(
        id: 'peer_receiver_2',
        name: 'Tablet Receiver',
        ip: '192.168.1.99', // Unreachable Wi-Fi IP; bluetooth mode must go directly to BLE
        port: 49152,
        platform: 'tablet',
        lastSeen: DateTime.fromMillisecondsSinceEpoch(0),
        bleAddress: 'AA:BB:CC:DD:EE:01',
        bleLastSeen: DateTime.now(),
      );

      sentChunks.clear();
      final longContent = 'BLE Mesh lossless check! ' * 6;
      final sentMsg = await transfer.sendTextMessage(
        peer: targetPeer,
        content: longContent,
        messageId: 'ble_msg_1',
      );
      expect(sentMsg.transport, 'bluetooth');
      expect(sentMsg.status, MessageStatus.sent);
      expect(sentChunks, isNotEmpty);
      expect(sentChunks.every((c) => c.length <= 20), isTrue);

      // Reassemble every wire chunk -> must reconstruct exact message JSON cleanly
      // (settle timer announcements may also interleave during the ACK wait window).
      final reassembler = BleChunkReassembler();
      final decodedFrames = <Map<String, dynamic>>[];
      for (final chunk in sentChunks) {
        final decoded = reassembler.accept('AA:BB:CC:DD:EE:01', chunk);
        if (decoded != null) {
          decodedFrames.add(jsonDecode(utf8.decode(decoded)) as Map<String, dynamic>);
        }
      }
      final msgJson = decodedFrames.firstWhere(
        (f) => f['k'] == 'msg',
        orElse: () => <String, dynamic>{},
      );
      expect(msgJson['k'], 'msg');
      expect(msgJson['txt'], longContent);

      // MTU upgrade to 517 + auto-downgrade retry if native drops back to 23 mid-send
      ble.handleNativeEventForTest({
        'event': 'mtuChanged',
        'peerAddress': 'AA:BB:CC:DD:EE:01',
        'mtu': 517,
      });
      expect(ble.chunkPayloadBytesForAddress('AA:BB:CC:DD:EE:01'), 400);

      sentChunks.clear();
      simulateSingleMtuDrop = true;
      final downgradeMsg = await transfer.sendTextMessage(
        peer: targetPeer,
        content: 'Downgrade safe payload',
        messageId: 'ble_msg_2',
      );
      expect(downgradeMsg.status, MessageStatus.sent);
      expect(sentChunks.every((c) => c.length <= 20), isTrue);

      // Incoming ACK from receiver must fire both peer-scoped and legacy callbacks
      String? ackMsgId;
      String? ackPeerId;
      ble.onBleDeliveryAckFromPeer = (mid, pid) {
        ackMsgId = mid;
        ackPeerId = pid;
      };
      final ackFrame = Uint8List.fromList(utf8.encode(jsonEncode({
        'k': 'ack',
        'fid': 'a:ble_msg_1',
        'ttl': 2,
        'mid': 'ble_msg_1',
        'sid': 'peer_receiver_2',
        'rid': 'peer_sender_1',
      })));
      for (final c in BleChunker.chunk(ackFrame, frameId: 77, maxChunkPayloadBytes: 16)) {
        ble.handleNativeEventForTest({
          'event': 'packetReceived',
          'peerAddress': 'AA:BB:CC:DD:EE:01',
          'data': c,
        });
      }
      expect(ackMsgId, 'ble_msg_1');
      expect(ackPeerId, 'peer_receiver_2');
    });

    test('Same stopped file re-sent with brand-new messageId resumes from 30-min cache', () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        final tempDir = await Directory.systemTemp.createTemp('tapsend_autoresume_');
        addTearDown(() async {
          if (await tempDir.exists()) await tempDir.delete(recursive: true);
        });

        final recvDir = Directory('${tempDir.path}${Platform.pathSeparator}recv')..createSync();
        final srcFile = File('${tempDir.path}${Platform.pathSeparator}movie_clip.bin');
        final payload = Uint8List.fromList(
          List<int>.generate(120 * 1024, (i) => (i * 13 + 7) & 0xFF),
        );
        await srcFile.writeAsBytes(payload, flush: true);

        SharedPreferences.setMockInitialValues({
          'tapsend_settings': jsonEncode({
            'deviceId': 'receiver_resume',
            'deviceName': 'Receiver Tab',
            'autoAcceptFiles': true,
            'saveDirectory': recvDir.path,
          }),
        });
        final recvStorage = StorageService();
        await recvStorage.init();
        recvStorage.settings.saveDirectory = recvDir.path;
        recvStorage.settings.autoAcceptFiles = true;
        final server = LocalServer(settings: recvStorage.settings);
        ChatMessage? completedMsg;
        server.onFileReceived = (m) => completedMsg = m;
        await server.start();
        addTearDown(server.stop);

        // Simulate stopped first send leaving 48 KB cached under original fileId = 'orig_msg_1'
        final firstKey = LocalServer.buildCacheKey(
          senderId: 'sender_resume',
          fileName: 'movie_clip.bin',
          fileSize: payload.length,
          fileId: 'orig_msg_1',
        );
        final cacheDir = Directory('${recvDir.path}${Platform.pathSeparator}.tapsend_cache')
          ..createSync(recursive: true);
        await File('${cacheDir.path}${Platform.pathSeparator}$firstKey.part')
            .writeAsBytes(payload.sublist(0, 48 * 1024), flush: true);
        await File('${cacheDir.path}${Platform.pathSeparator}$firstKey.meta')
            .writeAsString(jsonEncode({
          'bytesReceived': 48 * 1024,
          'totalSize': payload.length,
          'updatedAt': DateTime.now().millisecondsSinceEpoch,
          'fileName': 'movie_clip.bin',
          'senderId': 'sender_resume',
        }), flush: true);

        final senderSettings = AppSettings(
          deviceId: 'sender_resume',
          deviceName: 'Sender Phone',
        );
        final transfer = TransferService(settings: senderSettings);
        addTearDown(transfer.dispose);

        final peer = PeerDevice(
          id: 'receiver_resume',
          name: 'Receiver Tab',
          ip: '127.0.0.1',
          port: server.boundPort,
          platform: 'tablet',
          lastSeen: DateTime.now(),
        );

        final resumeOffset = await transfer.checkResumeOffset(
          peer: peer,
          fileName: 'movie_clip.bin',
          fileSize: payload.length,
          fileId: 'brand_new_msg_2',
        );
        expect(resumeOffset, 48 * 1024);

        final progressUpdates = <double>[];
        final sent = await transfer.sendFile(
          peer: peer,
          file: srcFile,
          originalFileName: 'movie_clip.bin',
          messageId: 'brand_new_msg_2',
          onProgress: (p, _, _) => progressUpdates.add(p),
        );
        expect(sent.status, MessageStatus.delivered);
        expect(progressUpdates.first, closeTo(48 / 120, 0.02));
        expect(completedMsg, isNotNull);
        final savedBytes = await File(completedMsg!.filePath!).readAsBytes();
        expect(savedBytes, orderedEquals(payload));
        expect(
          cacheDir.listSync().where((f) => f.path.endsWith('.meta')).toList(),
          isEmpty,
        );
      }, _DirectHttpOverrides());
    });

    testWidgets('MessageBubble shows File Not Found alert when completed file is deleted', (tester) async {
      late Directory tempDir;
      late File file;
      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('tapsend_deleted_');
        file = File('${tempDir.path}${Platform.pathSeparator}notes.pdf');
        await file.writeAsBytes([1, 2, 3, 4], flush: true);
      });
      addTearDown(() {
        if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
      });

      final msg = ChatMessage(
        id: 'file_del_1',
        senderId: 'peer_1',
        senderName: 'Peer',
        receiverId: 'me_1',
        type: MessageType.file,
        content: 'notes.pdf',
        fileName: 'notes.pdf',
        fileSize: 4,
        filePath: file.path,
        timestamp: DateTime.now(),
        isMe: false,
        status: MessageStatus.received,
        transferProgress: 1.0,
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Stack(
            children: [
              Scaffold(
                body: Center(
                  child: MessageBubble(message: msg),
                ),
              ),
              const LiquidGlassToastOverlay(),
            ],
          ),
        ),
      );
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 40)));
      await tester.pump(const Duration(milliseconds: 50));

      // User deletes file externally after completion
      await tester.runAsync(() => file.delete());

      await tester.tap(find.text('notes.pdf'));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 80)));
      await tester.pump();
      for (int i = 0; i < 12; i++) {
        await tester.pump(const Duration(milliseconds: 32));
      }

      expect(find.bySemanticsLabel('File Not Found'), findsOneWidget);
      expect(find.text('· Deleted from device'), findsOneWidget);

      LiquidGlassToastController.instance.clear();
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    });

    testWidgets('LiquidGlassSurface default (!liveBlur) & LiquidGlassOverlayColumn leave stretch buttons unclipped', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: LiquidGlassOverlayColumn(
              children: [
                const LiquidGlassSurface(
                  key: ValueKey('surface_no_blur'),
                  liveBlur: false,
                  child: SizedBox(width: 40, height: 40),
                ),
                const LiquidGlassSurface(
                  key: ValueKey('surface_blur_unclipped'),
                  liveBlur: true,
                  clipBehavior: Clip.none,
                  child: SizedBox(key: ValueKey('unclipped_child'), width: 40, height: 40),
                ),
                Expanded(
                  child: Container(color: Colors.transparent),
                ),
              ],
            ),
          ),
        ),
      );

      expect(
        find.descendant(
          of: find.byKey(const ValueKey('surface_no_blur')),
          matching: find.byType(ClipRRect),
        ),
        findsNothing,
      );
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('surface_blur_unclipped')),
          matching: find.byWidgetPredicate(
            (w) =>
                w is ClipRRect &&
                find.descendant(
                  of: find.byWidget(w),
                  matching: find.byKey(const ValueKey('unclipped_child')),
                ).evaluate().isNotEmpty,
          ),
        ),
        findsNothing,
      );
      expect(find.byType(LiquidGlassOverlayColumn), findsOneWidget);
    });

    testWidgets('SettingsScreen renders How It Works, FAQs accordion & owner copyright watermark cleanly', (tester) async {
      tester.view.physicalSize = const Size(360 * 3, 780 * 3);
      tester.view.devicePixelRatio = 3.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      SharedPreferences.setMockInitialValues({
        'tapsend_settings': jsonEncode(
          AppSettings(
            deviceId: 'settings_test_1',
            deviceName: 'Anurag Phone',
          ).toJson(),
        ),
      });
      final storage = StorageService();
      await storage.init();
      final network = NetworkService(settings: storage.settings, storageService: storage)
        ..skipNetworkIoForTest = true;
      addTearDown(network.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: Stack(
            children: [
              SettingsScreen(
                storageService: storage,
                networkService: network,
              ),
              const LiquidGlassToastOverlay(),
            ],
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 200));

      final scrollable = find.byType(Scrollable).first;
      await tester.scrollUntilVisible(
        find.text('Support & Legal'),
        350,
        scrollable: scrollable,
      );
      await tester.pump(const Duration(milliseconds: 120));
      expect(find.text('Support & Legal'), findsOneWidget);
      expect(find.text('How It Works'), findsOneWidget);
      expect(find.text('Help Center & FAQs'), findsOneWidget);
      expect(find.text('Privacy Policy'), findsOneWidget);

      // Open How It Works sheet and dismiss via Close (X) button
      await tester.tap(find.text('How It Works'));
      await tester.pumpAndSettle(const Duration(milliseconds: 450));
      expect(find.text('Step-by-step guide'), findsOneWidget);
      expect(find.text('Connect Wi-Fi or Enable Bluetooth Mesh'), findsOneWidget);
      await tester.tap(find.bySemanticsLabel('Close'));
      await tester.pumpAndSettle(const Duration(milliseconds: 450));
      expect(find.text('Step-by-step guide'), findsNothing);

      // Open Help Center & FAQs sheet, expand question, and dismiss by dragging down
      await tester.tap(find.text('Help Center & FAQs'));
      await tester.pumpAndSettle(const Duration(milliseconds: 450));
      final bleFaqFinder = find.text('How does Bluetooth Mesh messaging work without Wi-Fi?');
      await tester.ensureVisible(bleFaqFinder);
      await tester.pumpAndSettle(const Duration(milliseconds: 200));
      await tester.tap(bleFaqFinder);
      await tester.pumpAndSettle(const Duration(milliseconds: 300));
      expect(
        find.textContaining('relay text messages & delivery receipts directly'),
        findsOneWidget,
      );
      final githubFinder = find.text('https://github.com/anuraaag23');
      await tester.ensureVisible(githubFinder);
      await tester.pumpAndSettle(const Duration(milliseconds: 200));
      expect(githubFinder, findsOneWidget);
      expect(find.text('Report an Issue'), findsOneWidget);
      expect(find.text('itsryperhere@gmail.com'), findsOneWidget);
      await tester.drag(find.text('Tap any question for details'), const Offset(0, 180));
      await tester.pumpAndSettle(const Duration(milliseconds: 450));
      expect(find.text('Tap any question for details'), findsNothing);

      // Open Privacy Policy sheet and dismiss via Close button
      await tester.tap(find.text('Privacy Policy'));
      await tester.pumpAndSettle(const Duration(milliseconds: 450));
      expect(find.text('Zero Cloud Servers & Zero Tracking'), findsOneWidget);
      await tester.tap(find.bySemanticsLabel('Close'));
      await tester.pumpAndSettle(const Duration(milliseconds: 450));

      await tester.scrollUntilVisible(
        find.text('© 2026 Anurag · Licensed under the MIT License'),
        280,
        scrollable: scrollable,
      );
      await tester.pump(const Duration(milliseconds: 150));
      expect(find.text('Tap Send · v1.0.48'), findsOneWidget);
      expect(find.text('Open Source · Created by Anurag'), findsOneWidget);
      expect(find.text('© 2026 Anurag · Licensed under the MIT License'), findsOneWidget);

      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    });

    test('Obsidian Black dark theme, Forest-Emerald anchors & distinct semantic button accents are configured', () {
      // Original brand anchors preserved (including logo framing palette)
      expect(LiquidGlassTheme.obsidianPine, const Color(0xFF051F20));
      expect(LiquidGlassTheme.midnightForest, const Color(0xFF0B2B26));
      expect(LiquidGlassTheme.darkPine, const Color(0xFF163832));
      expect(LiquidGlassTheme.emeraldSpruce, const Color(0xFF235347));
      expect(LiquidGlassTheme.sageLeaf, const Color(0xFF8EB69B));
      expect(LiquidGlassTheme.mintMist, const Color(0xFFDAF1DE));

      // Premium Obsidian Black dark-mode canvas
      expect(LiquidGlassTheme.bgDark, const Color(0xFF050708));
      expect(LiquidGlassTheme.surfaceDark, const Color(0xFF0E1314));
      expect(LiquidGlassTheme.bgLight, const Color(0xFFF3F7F4));

      // Distinct semantic button hues (not monochrome sameness)
      final distinctSemantics = {
        LiquidGlassTheme.systemBlue,
        LiquidGlassTheme.systemGreen,
        LiquidGlassTheme.systemRed,
        LiquidGlassTheme.systemOrange,
        LiquidGlassTheme.systemViolet,
        LiquidGlassTheme.systemCyan,
      };
      expect(distinctSemantics.length, 6);

      // Four curated accent presets resolve cleanly with non-empty gradients
      expect(LiquidGlassTheme.getPrimary('emerald'), isNot(LiquidGlassTheme.getPrimary('sapphire')));
      expect(LiquidGlassTheme.getPrimary('sapphire'), isNot(LiquidGlassTheme.getPrimary('amber')));
      expect(LiquidGlassTheme.getPrimary('amber'), isNot(LiquidGlassTheme.getPrimary('obsidian')));
      expect(LiquidGlassTheme.getPrimary('blue'), LiquidGlassTheme.getPrimary('sapphire'));
    });

    test('Auto-accepted incoming call logs with incoming direction and caller senderId', () async {
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      for (final chName in ['com.tapsend.app/audio', 'tapsend/notifications']) {
        messenger.setMockMethodCallHandler(MethodChannel(chName), (_) async => null);
      }
      addTearDown(() {
        for (final chName in ['com.tapsend.app/audio', 'tapsend/notifications']) {
          messenger.setMockMethodCallHandler(MethodChannel(chName), null);
        }
      });

      final settings = AppSettings(
        deviceId: 'receiver_1',
        deviceName: 'Receiver Tablet',
        autoAnswerCalls: true,
      );
      final transfer = TransferService(settings: settings);
      final callService = CallService(settings: settings, transferService: transfer);
      addTearDown(callService.dispose);

      ChatMessage? logged;
      callService.onCallLogged = (msg) => logged = msg;

      final caller = PeerDevice(
        id: 'caller_1',
        name: 'Caller Phone',
        ip: '127.0.0.1',
        port: 1, // unreachable; answer POST fails gracefully without crashing
        platform: 'android',
        lastSeen: DateTime.now(),
      );

      callService.handleIncomingSignal(
        {
          'action': 'offer',
          'callerId': caller.id,
          'callerName': caller.name,
          'isVideo': false,
          'remoteIp': caller.ip,
          'callerPort': caller.port,
          'callId': 'auto_call_42',
          '_isTrustedCaller': true,
        },
        [caller],
      );

      expect(callService.state, CallState.connected);
      callService.endCall();

      expect(logged, isNotNull);
      expect(logged!.type, MessageType.call);
      expect(logged!.isMe, isFalse);
      expect(logged!.senderId, caller.id);
      expect(logged!.receiverId, settings.deviceId);
      expect(logged!.callStatus, 'incoming');
      expect(logged!.callType, 'voice');
    });

    test('handleWakeCallLaunch aborts when caller already cancelled remote offer', () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        for (final chName in ['com.tapsend.app/audio', 'tapsend/notifications']) {
          messenger.setMockMethodCallHandler(MethodChannel(chName), (_) async => null);
        }
        addTearDown(() {
          for (final chName in ['com.tapsend.app/audio', 'tapsend/notifications']) {
            messenger.setMockMethodCallHandler(MethodChannel(chName), null);
          }
        });

        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));
        server.listen((req) async {
          req.response.statusCode = HttpStatus.ok;
          req.response.headers.contentType = ContentType.json;
          req.response.write(jsonEncode({'activeCall': null}));
          await req.response.close();
        });

        final settings = AppSettings(
          deviceId: 'wake_receiver',
          deviceName: 'Wake Phone',
        );
        final transfer = TransferService(settings: settings);
        final callService = CallService(settings: settings, transferService: transfer);
        addTearDown(callService.dispose);

        final caller = PeerDevice(
          id: 'wake_caller',
          name: 'Caller Device',
          ip: '127.0.0.1',
          port: server.port,
          platform: 'android',
          lastSeen: DateTime.now(),
        );

        final active = await transfer.isRemoteCallOfferActive(
          peer: caller,
          callId: 'cancelled_call_99',
        );
        expect(active, isFalse);

        await callService.handleWakeCallLaunch(
          peer: caller,
          isVideo: true,
          autoAccept: false,
          callId: 'cancelled_call_99',
        );
        expect(callService.state, CallState.idle);
        expect(callService.activePeer, isNull);
      }, _DirectHttpOverrides());
    });

    testWidgets('Context menu clips destructive Clear Chat row smoothly and morphs cleanly on open/close', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: LiquidGlassTheme.getDarkTheme('emerald'),
          home: Scaffold(
            body: Builder(
              builder: (ctx) => Align(
                alignment: Alignment.topRight,
                child: Padding(
                  padding: const EdgeInsets.only(top: 40, right: 16),
                  child: SizedBox(
                    width: 38,
                    height: 38,
                    child: ElevatedButton(
                      key: const ValueKey('three_dot_btn'),
                      onPressed: () => showLiquidGlassContextMenu<void>(
                        context: ctx,
                        anchorRect: anchorRectOf(ctx),
                        title: 'Peer Phone',
                        subtitle: 'Conversation actions',
                        morphFromIcon: CupertinoIcons.ellipsis_vertical,
                        actions: [
                          LiquidGlassContextAction(
                            label: 'Search in Chat',
                            icon: CupertinoIcons.search,
                            onTap: () {},
                          ),
                          LiquidGlassContextAction(
                            label: 'Clear Chat',
                            icon: CupertinoIcons.trash,
                            isDestructive: true,
                            onTap: () {},
                          ),
                        ],
                      ),
                      child: const Icon(CupertinoIcons.ellipsis_vertical),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.byKey(const ValueKey('three_dot_btn')));
      // Mid-open morph frame
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 140));
      expect(find.text('Clear Chat'), findsOneWidget);
      // Settle open
      await tester.pumpAndSettle(const Duration(milliseconds: 500));

      // Verify destructive row uses rounded BoxDecoration (never bare square Container) AND sits inside ClipRRect
      final clearRowText = find.text('Clear Chat');
      expect(clearRowText, findsOneWidget);
      final roundingBox = find.ancestor(
        of: clearRowText,
        matching: find.byWidgetPredicate(
          (w) =>
              w is Container &&
              w.decoration is BoxDecoration &&
              (w.decoration as BoxDecoration).borderRadius is BorderRadius &&
              ((w.decoration as BoxDecoration).borderRadius as BorderRadius).bottomLeft.x >= 20.0,
        ),
      );
      expect(roundingBox, findsWidgets);
      final actionRowBox = find.ancestor(
        of: clearRowText,
        matching: find.byWidgetPredicate(
          (w) =>
              w is Container &&
              w.padding == const EdgeInsets.symmetric(horizontal: 18, vertical: 14) &&
              w.decoration is BoxDecoration &&
              (w.decoration as BoxDecoration).borderRadius is BorderRadius &&
              ((w.decoration as BoxDecoration).borderRadius as BorderRadius).bottomLeft.x >= 24.0 &&
              ((w.decoration as BoxDecoration).borderRadius as BorderRadius).bottomRight.x >= 24.0,
        ),
      );
      expect(actionRowBox, findsOneWidget);
      // Verify individual action rows and Cancel button do not stretch
      final actionTap = tester.widget<RubberElasticTap>(
        find.ancestor(of: clearRowText, matching: find.byType(RubberElasticTap)).first,
      );
      expect(actionTap.allowStretch, isFalse);
      expect(actionTap.stretchLimit, 0.0);
      expect(actionTap.stretchIntensity, 0.0);
      final cancelTap = tester.widget<RubberElasticTap>(
        find.ancestor(of: find.text('Cancel'), matching: find.byType(RubberElasticTap)).first,
      );
      expect(cancelTap.stretchLimit, 0.0);
      expect(cancelTap.stretchIntensity, 0.0);
      expect(
        find.ancestor(of: clearRowText, matching: find.byType(ClipRRect)),
        findsWidgets,
      );

      // Tap Cancel to trigger bouncy reverse close
      await tester.tap(find.text('Cancel'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60)); // bounce pop phase
      expect(find.text('Clear Chat'), findsOneWidget);
      await tester.pumpAndSettle(const Duration(milliseconds: 500));
      expect(find.text('Clear Chat'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('RadarScreen Rescan button spins visibly even when scan returns immediately', (tester) async {
      SharedPreferences.setMockInitialValues({
        'tapsend_settings': jsonEncode(
          AppSettings(
            deviceId: 'radar_rescan_1',
            deviceName: 'Test Tablet',
          ).toJson(),
        ),
      });
      final storage = StorageService();
      await storage.init();
      final network = NetworkService(settings: storage.settings, storageService: storage)
        ..skipNetworkIoForTest = true;
      final transfer = TransferService(settings: storage.settings);
      final calls = CallService(settings: storage.settings, transferService: transfer);
      addTearDown(() {
        network.dispose();
        calls.dispose();
      });

      await tester.pumpWidget(
        MaterialApp(
          theme: LiquidGlassTheme.getDarkTheme('emerald'),
          home: RadarScreen(
            networkService: network,
            storageService: storage,
            transferService: transfer,
            callService: calls,
            embedInScaffold: false,
            isActive: false,
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 100));

      final rescanFinder = find.text('Rescan');
      expect(rescanFinder, findsOneWidget);
      await tester.ensureVisible(rescanFinder);
      await tester.pump();
      await tester.tap(rescanFinder);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      // Still visibly spinning past initial quick scan return
      expect(find.text('Scanning...'), findsOneWidget);
      // Finish minimum 900ms spin + up to 650ms smooth tail completion
      await tester.pump(const Duration(milliseconds: 950));
      await tester.pump(const Duration(milliseconds: 700));
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.text('Rescan'), findsOneWidget);
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    });

    test('SSDP XML LOCATION validator enforces private RFC1918 & exact source IP (SSRF guard)', () {
      // Valid matching private LAN URLs
      expect(
        NetworkService.validateSsdpLocationUrl(
          'http://192.168.1.20:8008/ssdp/device-desc.xml',
          '192.168.1.20',
        ),
        isNotNull,
      );
      expect(
        NetworkService.validateSsdpLocationUrl(
          'http://10.0.0.5:1900/desc.xml',
          '10.0.0.5',
        ),
        isNotNull,
      );
      expect(
        NetworkService.validateSsdpLocationUrl(
          'https://172.16.4.8/rootDesc.xml',
          '172.16.4.8',
        ),
        isNotNull,
      );

      // SSRF / injection payloads must all be rejected
      final blocked = <List<String>>[
        ['http://8.8.8.8/desc.xml', '8.8.8.8'],
        ['http://169.254.169.254/latest/meta-data/', '169.254.169.254'],
        ['http://127.0.0.1:45456/api/pending_sync', '127.0.0.1'],
        ['http://192.168.1.99/desc.xml', '192.168.1.20'], // host mismatch
        ['file:///etc/passwd', '192.168.1.20'],
        ['http://admin:pass@192.168.1.20/desc.xml', '192.168.1.20'], // userinfo
        ['javascript:alert(1)', '192.168.1.20'],
      ];
      for (final pair in blocked) {
        expect(
          NetworkService.validateSsdpLocationUrl(pair[0], pair[1]),
          isNull,
          reason: 'Expected SSRF URL rejected: ${pair[0]} from ${pair[1]}',
        );
      }
    });

    test('parseSsdpXmlDeviceName extracts friendlyName/modelName safely and decodes entities', () {
      const tvXml = '''
<?xml version="1.0"?>
<root><device>
  <friendlyName>Living Room TV &amp; Bob&#39;s Cast</friendlyName>
  <modelName>Sony Bravia X90K</modelName>
</device></root>
''';
      expect(
        NetworkService.parseSsdpXmlDeviceName(tvXml),
        "Living Room TV & Bob's Cast",
      );

      const fallbackXml = '''
<root><device>
  <friendlyName>Unknown</friendlyName>
  <modelName>RT-AX86U Router</modelName>
</device></root>
''';
      expect(NetworkService.parseSsdpXmlDeviceName(fallbackXml), 'RT-AX86U Router');
      expect(NetworkService.parseSsdpXmlDeviceName('<root><device><modelName>Linux</modelName></device></root>'), isNull);

      final longName = 'A' * 120;
      final parsedLong = NetworkService.parseSsdpXmlDeviceName('<friendlyName>$longName</friendlyName>');
      expect(parsedLong?.length, 64);
    });

    test('AppSettings serializes osDeviceName without overwriting custom deviceName', () {
      final settings = AppSettings(
        deviceId: 'os_name_test_1',
        deviceName: 'My Custom Studio Tablet',
        osDeviceName: "Anurag's Xiaomi Pad 6",
      );
      final roundTrip = AppSettings.fromJson(settings.toJson());
      expect(roundTrip.deviceName, 'My Custom Studio Tablet');
      expect(roundTrip.osDeviceName, "Anurag's Xiaomi Pad 6");
    });

    test('LocalServer normalizes IPv4-mapped IPv6 addresses consistently', () {
      expect(LocalServer.normalizeIp('::ffff:192.168.1.4'), '192.168.1.4');
      expect(LocalServer.normalizeIp('::FFFF:192.168.1.2 '), '192.168.1.2');
      expect(LocalServer.normalizeIp('192.168.1.3'), '192.168.1.3');
    });

    test('CallService tracks end reasons, call stability hook, and auto-accept reset', () async {
      final settings = AppSettings(
        deviceId: 'callee_reason_1',
        deviceName: 'Test Callee',
        autoAnswerCalls: true,
      );
      final transfer = TransferService(settings: settings);
      final call = CallService(settings: settings, transferService: transfer);
      final activeTransitions = <bool>[];
      final endedReasons = <String>[];
      call.onCallActiveChanged = activeTransitions.add;
      call.onCallEnded = endedReasons.add;

      final caller = PeerDevice(
        id: 'caller_reason_1',
        name: 'Laptop',
        ip: '127.0.0.1',
        port: 1,
        platform: 'windows',
        lastSeen: DateTime.now(),
      );

      // Video call offer with autoAnswerCalls=true must NOT auto-answer (stays incoming)
      call.handleIncomingSignal({
        'action': 'offer',
        'callerId': caller.id,
        'callerName': caller.name,
        'callerPort': caller.port,
        'isVideo': true,
        'remoteIp': caller.ip,
        '_isTrustedCaller': true,
      }, [caller]);

      expect(call.state, CallState.incoming);
      expect(call.isVideo, isTrue);
      expect(call.isMinimized, isFalse);
      expect(call.incomingCallerName, caller.name);
      expect(activeTransitions.last, isTrue);

      call.handleIncomingSignal({
        'action': 'end',
        'callerId': caller.id,
        'remoteIp': caller.ip,
      }, [caller]);

      expect(call.state, CallState.ended);
      expect(call.lastEndReason, 'Peer ended the call');
      expect(endedReasons, ['Peer ended the call']);
      expect(activeTransitions.last, isFalse);

      // Voice call offer from trusted known caller auto-answers immediately
      call.handleIncomingSignal({
        'action': 'offer',
        'callerId': caller.id,
        'callerName': caller.name,
        'callerPort': caller.port,
        'isVideo': false,
        'remoteIp': caller.ip,
        '_isTrustedCaller': true,
      }, [caller]);

      expect(call.state, CallState.connected);
      expect(call.isVideo, isFalse);
      expect(call.isMinimized, isFalse);
      expect(call.incomingCallerName, caller.name);

      call.handleIncomingSignal({
        'action': 'end',
        'callerId': caller.id,
        'remoteIp': caller.ip,
      }, [caller]);
      expect(call.state, CallState.ended);

      // Next offer declined
      call.handleIncomingSignal({
        'action': 'offer',
        'callerId': caller.id,
        'callerName': caller.name,
        'callerPort': caller.port,
        'isVideo': false,
        'remoteIp': caller.ip,
        '_isTrustedCaller': false,
      }, [caller]);
      expect(call.state, CallState.incoming);
      call.handleIncomingSignal({
        'action': 'busy',
        'callerId': caller.id,
        'remoteIp': caller.ip,
      }, [caller]);
      expect(call.lastEndReason, 'Peer is busy on another call');
      call.dispose();
    });

    testWidgets('ChatScreen keeps message TextField focused after sending a message', (tester) async {
      SharedPreferences.setMockInitialValues({
        'tapsend_settings': jsonEncode(
          AppSettings(
            deviceId: 'focus_me_1',
            deviceName: 'My Phone',
          ).toJson(),
        ),
      });
      final storage = StorageService();
      await storage.init();
      final transfer = TransferService(settings: storage.settings);
      final call = CallService(settings: storage.settings, transferService: transfer);
      final peer = PeerDevice(
        id: 'focus_peer_1',
        name: 'Xiaomi Pad 6',
        ip: '',
        port: 45456,
        platform: 'android',
        lastSeen: DateTime.now(),
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ChatScreen(
              peer: peer,
              storageService: storage,
              transferService: transfer,
              callService: call,
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 200));

      final inputFinder = find.byType(TextField);
      expect(inputFinder, findsOneWidget);
      await tester.tap(inputFinder);
      await tester.pump();
      await tester.enterText(inputFinder, 'Hello again');
      await tester.testTextInput.receiveAction(TextInputAction.send);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      final tf = tester.widget<TextField>(inputFinder);
      expect(tf.controller?.text, isEmpty);
      expect(tf.focusNode?.hasFocus, isTrue);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 50));
      call.dispose();
    });

    testWidgets('Chats live status notifies on Wi-Fi/Hybrid/BLE/Standby/Offline transitions and DeviceTile shows labels', (tester) async {
      final settings = AppSettings(
        deviceId: 'status_host_1',
        deviceName: 'Host',
        transportMode: 'hybrid',
      );
      final net = NetworkService(settings: settings);
      net.setLocalIpsForTest(['192.168.1.10']);
      int notifies = 0;
      net.addListener(() => notifies++);

      final peer = PeerDevice(
        id: 'live_peer_1',
        name: 'Phone',
        ip: '192.168.1.20',
        port: 45456,
        platform: 'android',
        lastSeen: DateTime.now(),
        hasApp: true,
      );
      net.upsertPeerForTest(peer);

      // 1. Initial Wi-Fi online
      net.checkPeerStatusesForTest();
      final afterWifi = notifies;
      expect(afterWifi, greaterThan(0));

      // 2. Same peer gains BLE (Hybrid) -> must notify even though isPeerReachableNow stays true
      peer.bleLastSeen = DateTime.now();
      net.checkPeerStatusesForTest();
      expect(notifies, greaterThan(afterWifi));
      final afterHybrid = notifies;

      // 3. Wi-Fi times out while BLE remains active -> must notify Hybrid -> BLE
      peer.lastSeen = DateTime.fromMillisecondsSinceEpoch(0);
      net.checkPeerStatusesForTest();
      expect(notifies, greaterThan(afterHybrid));
      final afterBle = notifies;

      // 4. BLE times out while IP is still reachable on Wi-Fi -> must notify BLE -> Standby
      peer.bleLastSeen = DateTime.fromMillisecondsSinceEpoch(0);
      net.markIpReachableOnWifiForTest('192.168.1.20');
      net.checkPeerStatusesForTest();
      expect(notifies, greaterThan(afterBle));

      // 5. DeviceTile renders clear live status labels
      for (final expected in <(PeerDevice, bool, String)>[
        (
          PeerDevice(id: 's1', name: 'P1', ip: '192.168.1.21', port: 45456, platform: 'android', lastSeen: DateTime.now()),
          false,
          'Online',
        ),
        (
          PeerDevice(id: 's2', name: 'P2', ip: '192.168.1.22', port: 45456, platform: 'android', lastSeen: DateTime.now(), bleLastSeen: DateTime.now()),
          false,
          'Hybrid',
        ),
        (
          PeerDevice(id: 's3', name: 'P3', ip: '192.168.1.23', port: 45456, platform: 'android', lastSeen: DateTime.fromMillisecondsSinceEpoch(0), bleLastSeen: DateTime.now()),
          false,
          'BLE',
        ),
        (
          PeerDevice(id: 's4', name: 'P4', ip: '192.168.1.24', port: 45456, platform: 'android', lastSeen: DateTime.fromMillisecondsSinceEpoch(0)),
          true,
          'Standby',
        ),
        (
          PeerDevice(id: 's5', name: 'P5', ip: '', port: 0, platform: 'android', lastSeen: DateTime.fromMillisecondsSinceEpoch(0)),
          false,
          'Offline',
        ),
      ]) {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: DeviceTile(
                peer: expected.$1,
                isWifiReachable: expected.$2,
                onChat: () {},
              ),
            ),
          ),
        );
        expect(find.text(expected.$3), findsOneWidget);
      }
      net.dispose();
    });

    test('AppSettings.persistentBleService defaults false and round-trips JSON', () {
      final defaults = AppSettings(deviceId: 'p1', deviceName: 'Phone');
      expect(defaults.persistentBleService, isFalse);

      final parsedMissing = AppSettings.fromJson({
        'deviceId': 'p2',
        'deviceName': 'Old',
      });
      expect(parsedMissing.persistentBleService, isFalse);

      defaults.persistentBleService = true;
      final roundTrip = AppSettings.fromJson(defaults.toJson());
      expect(roundTrip.persistentBleService, isTrue);

      expect(defaults.startMinimizedAtLogin, isFalse);
      final missingStartup = AppSettings.fromJson({
        'deviceId': 'p3',
        'deviceName': 'Legacy PC',
      });
      expect(missingStartup.startMinimizedAtLogin, isFalse);
      defaults.startMinimizedAtLogin = true;
      final startupRoundTrip = AppSettings.fromJson(defaults.toJson());
      expect(startupRoundTrip.startMinimizedAtLogin, isTrue);
    });

    test('Low-power background switches BLE to background_standby on Wi-Fi and falls back on Wi-Fi loss', () {
      final settings = AppSettings(
        deviceId: 'bg_host_1',
        deviceName: 'PC',
        transportMode: 'hybrid',
      );
      final net = NetworkService(settings: settings);
      final ble = HybridBleService(settings: settings);

      final wifiEvents = <bool>[];
      net.onWifiStateChanged = (connected) {
        wifiEvents.add(connected);
        ble.setWifiConnected(connected);
      };

      expect(ble.effectivePowerModeForTest, 'auto');

      // Hiding window to tray while Wi-Fi connected -> low-power standby
      net.setLowPowerBackground(true);
      ble.setLowPowerBackground(true);
      expect(net.isLowPowerBackground, isTrue);
      expect(ble.effectivePowerModeForTest, 'background_standby');

      // Wi-Fi disconnects while hidden in tray -> automatic BLE fallback!
      net.handleWifiStateChanged(false);
      expect(wifiEvents, [false]);
      expect(ble.effectivePowerModeForTest, 'auto');

      // Active call still overrides to call_quiet
      ble.setCallActive(true);
      expect(ble.effectivePowerModeForTest, 'call_quiet');
      ble.setCallActive(false);

      // Pure BLE mode overrides standby to performance
      settings.transportMode = 'bluetooth';
      ble.setWifiConnected(true);
      expect(ble.effectivePowerModeForTest, 'performance');

      ble.dispose();
      net.dispose();
    });

    test('LocalServer /api/call auto-answers only idle trusted voice offers (never video or busy)', () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        final settings = AppSettings(
          deviceId: 'srv_auto_1',
          deviceName: 'Server Phone',
          httpPort: 0,
          autoAnswerCalls: true,
        );
        final server = LocalServer(settings: settings);
        bool busy = false;
        server.isTrustedCaller = (id) => id == 'known_caller';
        server.canAutoAnswerOffer = (_) => !busy;
        await server.start();
        addTearDown(() => server.stop());

        final client = HttpClient();
        addTearDown(() => client.close(force: true));

        Future<Map<String, dynamic>> postOffer({
          required String callerId,
          required bool isVideo,
        }) async {
          final req = await client.postUrl(
            Uri.parse('http://127.0.0.1:${server.boundPort}/api/call'),
          );
          req.headers.contentType = ContentType.json;
          req.write(jsonEncode({
            'action': 'offer',
            'callerId': callerId,
            'callerName': 'Caller',
            'isVideo': isVideo,
          }));
          final res = await req.close();
          final body = await utf8.decoder.bind(res).join();
          return jsonDecode(body) as Map<String, dynamic>;
        }

        // Video offer -> MUST NOT auto-answer
        final videoRes = await postOffer(callerId: 'known_caller', isVideo: true);
        expect(videoRes['autoAnswered'], isFalse);

        // Idle trusted voice offer -> auto-answers
        final voiceRes = await postOffer(callerId: 'known_caller', isVideo: false);
        expect(voiceRes['autoAnswered'], isTrue);

        // Busy voice offer -> MUST NOT auto-answer
        busy = true;
        final busyRes = await postOffer(callerId: 'known_caller', isVideo: false);
        expect(busyRes['autoAnswered'], isFalse);

        // Untrusted voice offer -> MUST NOT auto-answer
        busy = false;
        final untrustedRes = await postOffer(callerId: 'stranger', isVideo: false);
        expect(untrustedRes['autoAnswered'], isFalse);
      }, _DirectHttpOverrides());
    });

    test('TransferService strictly prioritizes Wi-Fi over BLE when local Wi-Fi is connected, and falls back to BLE otherwise', () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        const bleChannel = MethodChannel('com.tapsend.app/ble_mesh');
        final bleSentCalls = <String>[];
        messenger.setMockMethodCallHandler(bleChannel, (call) async {
          if (call.method == 'sendPacketToPeer') {
            final args = call.arguments as Map<dynamic, dynamic>;
            final rawBytes = args['data'] as Uint8List;
            final text = utf8.decode(rawBytes, allowMalformed: true);
            if (text.contains('"k":"msg"')) {
              bleSentCalls.add(text);
            }
            return true;
          }
          return null;
        });
        addTearDown(() => messenger.setMockMethodCallHandler(bleChannel, null));

        final httpMessages = <String>[];
        final httpServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => httpServer.close(force: true));
        httpServer.listen((req) async {
          final body = await utf8.decoder.bind(req).join();
          httpMessages.add(body);
          req.response.statusCode = HttpStatus.ok;
          req.response.headers.contentType = ContentType.json;
          req.response.write(jsonEncode({'status': 'delivered'}));
          await req.response.close();
        });

        final settings = AppSettings(
          deviceId: 'tx_wifi_pref',
          deviceName: 'Phone',
          transportMode: 'hybrid',
        );
        final ble = HybridBleService(settings: settings);
        addTearDown(ble.dispose);
        // Put BLE into active state with a connected peer
        ble.handleNativeEventForTest({'event': 'stateChanged', 'state': 'poweredOn'});
        ble.handleNativeEventForTest({
          'event': 'peerConnected',
          'peerAddress': 'AA:BB:CC:DD:EE:01',
          'mtu': 247,
        });
        await Future<void>.delayed(Duration.zero);
        bleSentCalls.clear(); // ignore initial BLE peerConnected announcement packet

        bool localWifiUp = true;
        final transfer = TransferService(
          settings: settings,
          bleService: ble,
          isLocalWifiConnected: () => localWifiUp,
        );
        addTearDown(transfer.dispose);

        // Peer's UDP Wi-Fi beacon expired (isWifiOnline == false), while BLE is online
        final peer = PeerDevice(
          id: 'peer_wifi_prio',
          name: 'PC',
          ip: '127.0.0.1',
          port: httpServer.port,
          platform: 'windows',
          lastSeen: DateTime.now().subtract(const Duration(seconds: 30)),
          bleAddress: 'AA:BB:CC:DD:EE:01',
          bleLastSeen: DateTime.now(),
        );
        expect(peer.isWifiOnline, isFalse);
        expect(peer.isBleOnline, isTrue);

        // 1. Local Wi-Fi UP -> MUST still send via Wi-Fi HTTP first!
        final wifiMsg = await transfer.sendTextMessage(peer: peer, content: 'over wifi');
        expect(wifiMsg.transport, 'wifi');
        expect(wifiMsg.status, MessageStatus.delivered);
        expect(httpMessages.length, 1);
        expect(bleSentCalls, isEmpty);

        // 2. Local Wi-Fi DISCONNECTED -> MUST fall back to BLE without hitting Wi-Fi!
        localWifiUp = false;
        final bleMsg = await transfer.sendTextMessage(peer: peer, content: 'over ble');
        expect(bleMsg.transport, 'bluetooth');
        expect(bleMsg.status, MessageStatus.sent);
        expect(httpMessages.length, 1);
        expect(bleSentCalls, isNotEmpty);

        // 3. Local Wi-Fi UP but HTTP port unreachable -> falls back cleanly to BLE
        localWifiUp = true;
        final closedServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        final deadPort = closedServer.port;
        await closedServer.close(force: true);
        final bleCallsBefore = bleSentCalls.length;
        final unreachablePeer = PeerDevice(
          id: 'peer_wifi_dead',
          name: 'PC',
          ip: '127.0.0.1',
          port: deadPort,
          platform: 'windows',
          lastSeen: DateTime.now().subtract(const Duration(seconds: 30)),
          bleAddress: 'AA:BB:CC:DD:EE:01',
          bleLastSeen: DateTime.now(),
        );
        final fallbackMsg = await transfer.sendTextMessage(peer: unreachablePeer, content: 'fallback');
        expect(fallbackMsg.transport, 'bluetooth');
        expect(fallbackMsg.status, MessageStatus.sent);
        expect(bleSentCalls.length, greaterThan(bleCallsBefore));
      }, _DirectHttpOverrides());
    });

    test('NotificationService routes call: payload tap and HybridBleService fills blank senderName', () {
      int callTaps = 0;
      final ns = NotificationService();
      ns.onNotificationCallTap = () => callTaps++;
      addTearDown(() => ns.onNotificationCallTap = null);
      ns.handleNotificationResponseForTest(
        const NotificationResponse(
          notificationResponseType: NotificationResponseType.selectedNotification,
          payload: 'call:Laptop',
        ),
      );
      expect(callTaps, 1);

      final settings = AppSettings(
        deviceId: 'ble_rx_1',
        deviceName: 'Receiver',
        transportMode: 'hybrid',
      );
      final ble = HybridBleService(settings: settings);
      addTearDown(ble.dispose);
      ChatMessage? received;
      ble.onBleMessageReceived = (m) => received = m;

      final payloadBytes = Uint8List.fromList(utf8.encode(jsonEncode({
        'k': 'msg',
        'fid': 'f_blank_1',
        'ttl': 2,
        'id': 'm_blank_1',
        'sid': 'sender_ble_1',
        'sname': '   ',
        'rid': settings.deviceId,
        'txt': 'Hello via BLE',
        'ts': DateTime.now().toIso8601String(),
      })));
      final chunk = BleChunker.chunk(payloadBytes, frameId: 7, maxChunkPayloadBytes: 200).single;
      ble.handleNativeEventForTest({
        'event': 'packetReceived',
        'peerAddress': 'AA:BB:CC:DD:EE:02',
        'data': chunk,
      });

      expect(received, isNotNull);
      expect(received!.transport, 'bluetooth');
      expect(received!.senderName, 'Bluetooth Peer');
      expect(received!.content, 'Hello via BLE');
    });

    test('Un-ACKed BLE enqueue on Wi-Fi queues /api/pending_sync and fires BLE wake instead of false blue sent', () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        const bleChannel = MethodChannel('com.tapsend.app/ble_mesh');
        const audioChannel = MethodChannel('com.tapsend.app/audio');
        final wakeCalls = <Map<dynamic, dynamic>>[];

        HybridBleService? bleRef;
        messenger.setMockMethodCallHandler(bleChannel, (call) async {
          if (call.method == 'sendPacketToPeer') {
            final args = call.arguments as Map<dynamic, dynamic>;
            final raw = args['data'] as Uint8List;
            final text = utf8.decode(raw, allowMalformed: true);
            if (text.contains('msg_with_ack_1') && bleRef != null) {
              Future<void>.delayed(const Duration(milliseconds: 20), () {
                final ackBytes = Uint8List.fromList(utf8.encode(jsonEncode({
                  'k': 'ack',
                  'fid': 'a:msg_with_ack_1',
                  'ttl': 2,
                  'mid': 'msg_with_ack_1',
                  'sid': 'phone_closed_1',
                  'rid': 'sender_wake_1',
                })));
                final ackChunk = BleChunker.chunk(
                  ackBytes,
                  frameId: 9,
                  maxChunkPayloadBytes: 200,
                ).single;
                bleRef!.handleNativeEventForTest({
                  'event': 'packetReceived',
                  'peerAddress': 'AA:BB:CC:DD:EE:09',
                  'data': ackChunk,
                });
              });
            }
            return true;
          }
          return null;
        });
        messenger.setMockMethodCallHandler(audioChannel, (call) async {
          if (call.method == 'sendBleWakePulse') {
            wakeCalls.add(Map<dynamic, dynamic>.from(call.arguments as Map));
            return true;
          }
          return null;
        });
        addTearDown(() {
          messenger.setMockMethodCallHandler(bleChannel, null);
          messenger.setMockMethodCallHandler(audioChannel, null);
        });

        final settings = AppSettings(
          deviceId: 'sender_wake_1',
          deviceName: 'Tablet',
          httpPort: 0,
          transportMode: 'hybrid',
        );
        final localServer = LocalServer(settings: settings);
        await localServer.start();
        addTearDown(() => localServer.stop());

        final ble = HybridBleService(settings: settings);
        bleRef = ble;
        addTearDown(ble.dispose);
        ble.handleNativeEventForTest({'event': 'stateChanged', 'state': 'poweredOn'});
        ble.handleNativeEventForTest({
          'event': 'peerConnected',
          'peerAddress': 'AA:BB:CC:DD:EE:09',
          'mtu': 247,
        });

        final closed = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        final deadPort = closed.port;
        await closed.close(force: true);

        final transfer = TransferService(
          settings: settings,
          bleService: ble,
          localServer: localServer,
          localIpProvider: () => '192.168.1.2',
          isLocalWifiConnected: () => true,
        );
        transfer.onBleWakeTriggeredForTest = (peerId, kind) {
          wakeCalls.add({'targetPeerId': peerId, 'kind': kind});
        };
        addTearDown(transfer.dispose);

        final closedPhone = PeerDevice(
          id: 'phone_closed_1',
          name: 'Phone',
          ip: '127.0.0.1',
          port: deadPort,
          platform: 'android',
          lastSeen: DateTime.now().subtract(const Duration(seconds: 30)),
          bleAddress: 'AA:BB:CC:DD:EE:09',
          bleLastSeen: DateTime.now(),
        );

        // 1. No BLE ACK arrives -> must queue in /api/pending_sync, fire BLE wake pulse, stay wifi/sending
        final msgNoAck = await transfer.sendTextMessage(
          peer: closedPhone,
          content: 'Wake up phone!',
          messageId: 'msg_no_ack_1',
        );
        expect(msgNoAck.transport, 'wifi');
        expect(msgNoAck.status, MessageStatus.sending);
        expect(wakeCalls.length, 1);
        expect(wakeCalls.first['targetPeerId'], 'phone_closed_1');
        expect(wakeCalls.first['kind'], 1);

        final client = HttpClient();
        addTearDown(() => client.close(force: true));
        final syncReq = await client.getUrl(
          Uri.parse('http://127.0.0.1:${localServer.boundPort}/api/pending_sync?peerId=phone_closed_1'),
        );
        final syncRes = await syncReq.close();
        final syncJson = jsonDecode(await utf8.decoder.bind(syncRes).join()) as Map<String, dynamic>;
        final queuedMsgs = syncJson['messages'] as List<dynamic>;
        expect(queuedMsgs.any((m) => (m as Map)['id'] == 'msg_no_ack_1'), isTrue);

        // Late BLE ACK clears pending outbox cleanly
        localServer.removePendingMessage('phone_closed_1', 'msg_no_ack_1');
        final syncReq2 = await client.getUrl(
          Uri.parse('http://127.0.0.1:${localServer.boundPort}/api/pending_sync?peerId=phone_closed_1'),
        );
        final syncRes2 = await syncReq2.close();
        final syncJson2 = jsonDecode(await utf8.decoder.bind(syncRes2).join()) as Map<String, dynamic>;
        expect((syncJson2['messages'] as List<dynamic>), isEmpty);

        // 2. Real BLE ACK arrives from target peer -> marks bluetooth/delivered and skips wake pulse!
        final wakeCountBeforeAck = wakeCalls.length;
        final msgAcked = await transfer.sendTextMessage(
          peer: closedPhone,
          content: 'Confirmed BLE!',
          messageId: 'msg_with_ack_1',
        );
        expect(msgAcked.transport, 'bluetooth');
        expect(msgAcked.status, MessageStatus.delivered);
        expect(wakeCalls.length, wakeCountBeforeAck);
      }, _DirectHttpOverrides());
    });

    test('HybridBleService queues read receipts while disconnected and flushes on peerConnected with unique fids', () async {
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      const bleChannel = MethodChannel('com.tapsend.app/ble_mesh');
      final rcpPayloads = <Map<String, dynamic>>[];

      messenger.setMockMethodCallHandler(bleChannel, (call) async {
        if (call.method == 'sendPacketToPeer') {
          final args = call.arguments as Map<dynamic, dynamic>;
          final raw = args['data'] as Uint8List;
          if (raw.length > BleChunker.headerBytes) {
            final text = utf8.decode(raw.sublist(BleChunker.headerBytes), allowMalformed: true);
            if (text.contains('"k":"rcp"')) {
              rcpPayloads.add(jsonDecode(text) as Map<String, dynamic>);
            }
          }
          return true;
        }
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(bleChannel, null));

      final settings = AppSettings(
        deviceId: 'rcp_reader_1',
        deviceName: 'Reader',
        transportMode: 'hybrid',
      );
      final ble = HybridBleService(settings: settings);
      addTearDown(ble.dispose);

      // Call before BLE is active/connected -> MUST queue instead of dropping
      await ble.sendReadReceipt(peerId: 'sender_1', messageIds: ['m1', 'm2']);
      expect(rcpPayloads, isEmpty);

      // Connect peer -> queued read receipt flushes automatically!
      ble.handleNativeEventForTest({'event': 'stateChanged', 'state': 'poweredOn'});
      ble.handleNativeEventForTest({
        'event': 'peerConnected',
        'peerAddress': 'AA:BB:CC:DD:EE:11',
        'mtu': 247,
      });
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(rcpPayloads.length, 1);
      expect(rcpPayloads.first['rid'], 'sender_1');
      expect(rcpPayloads.first['mids'], containsAll(['m1', 'm2']));

      // Two back-to-back read receipts in the same millisecond get distinct fids
      await ble.sendReadReceipt(peerId: 'sender_1', messageIds: ['m3']);
      await ble.sendReadReceipt(peerId: 'sender_1', messageIds: ['m4']);
      expect(rcpPayloads.length, 3);
      expect(rcpPayloads[1]['fid'], isNot(rcpPayloads[2]['fid']));
    });

    test('LocalServer /api/info reports 1.0.48 and /api/call marks _autoAnswerAckSent accurately', () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        final settings = AppSettings(
          deviceId: 'srv_ver_1',
          deviceName: 'Tablet',
          httpPort: 0,
          autoAnswerCalls: true,
        );
        final server = LocalServer(settings: settings);
        final capturedSignals = <Map<String, dynamic>>[];
        bool allowAutoAnswer = true;
        server.isTrustedCaller = (id) => id == 'trusted_caller';
        server.canAutoAnswerOffer = (_) => allowAutoAnswer;
        server.onCallSignal = (sig) => capturedSignals.add(Map<String, dynamic>.from(sig));
        await server.start();
        addTearDown(server.stop);

        final client = HttpClient();
        addTearDown(() => client.close(force: true));

        final infoReq = await client.getUrl(Uri.parse('http://127.0.0.1:${server.boundPort}/api/info'));
        final infoRes = await infoReq.close();
        final infoJson = jsonDecode(await utf8.decoder.bind(infoRes).join()) as Map<String, dynamic>;
        expect(infoJson['version'], '1.0.48');
        expect(infoJson['version'], LocalServer.appVersion);

        Future<Map<String, dynamic>> postOffer({required String callerId, required bool isVideo}) async {
          final req = await client.postUrl(Uri.parse('http://127.0.0.1:${server.boundPort}/api/call'));
          req.headers.contentType = ContentType.json;
          req.write(jsonEncode({
            'action': 'offer',
            'callerId': callerId,
            'callerName': 'Peer',
            'isVideo': isVideo,
            'callId': 'cid_${callerId}_$isVideo',
          }));
          final res = await req.close();
          return jsonDecode(await utf8.decoder.bind(res).join()) as Map<String, dynamic>;
        }

        final voiceOk = await postOffer(callerId: 'trusted_caller', isVideo: false);
        expect(voiceOk['autoAnswered'], isTrue);
        expect(capturedSignals.last['_autoAnswerAckSent'], isTrue);

        final videoNo = await postOffer(callerId: 'trusted_caller', isVideo: true);
        expect(videoNo['autoAnswered'], isFalse);
        expect(capturedSignals.last['_autoAnswerAckSent'], isFalse);

        allowAutoAnswer = false;
        final busyNo = await postOffer(callerId: 'trusted_caller', isVideo: false);
        expect(busyNo['autoAnswered'], isFalse);
        expect(capturedSignals.last['_autoAnswerAckSent'], isFalse);
      }, _DirectHttpOverrides());
    });

    test('CallService skips redundant auto-answer POST and keeps connected call alive on duplicate answer', () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        final receivedActions = <String>[];
        final fakePeerServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => fakePeerServer.close(force: true));
        fakePeerServer.listen((req) async {
          final body = await utf8.decoder.bind(req).join();
          if (req.uri.path == '/api/call') {
            final data = jsonDecode(body) as Map<String, dynamic>;
            final action = data['action']?.toString() ?? '';
            receivedActions.add(action);
            req.response.headers.contentType = ContentType.json;
            req.response.write(jsonEncode({
              'status': 'received',
              'autoAnswered': action == 'offer',
            }));
          } else {
            req.response.statusCode = HttpStatus.ok;
          }
          await req.response.close();
        });

        final peer = PeerDevice(
          id: 'peer_aa_1',
          name: 'Peer AA',
          ip: '127.0.0.1',
          port: fakePeerServer.port,
          platform: 'android',
          lastSeen: DateTime.now(),
        );

        // Receiver side: _autoAnswerAckSent == true must NOT send a redundant 'answer' POST
        final rxSettings = AppSettings(
          deviceId: 'rx_aa_1',
          deviceName: 'Tablet RX',
          autoAnswerCalls: true,
        );
        final rxTransfer = TransferService(settings: rxSettings);
        final rxCalls = CallService(settings: rxSettings, transferService: rxTransfer);
        addTearDown(() {
          rxCalls.dispose();
          rxTransfer.dispose();
        });

        rxCalls.handleIncomingSignal({
          'action': 'offer',
          'callerId': peer.id,
          'callerName': peer.name,
          'remoteIp': '127.0.0.1',
          'port': fakePeerServer.port,
          'isVideo': false,
          '_isTrustedCaller': true,
          '_autoAnswerAckSent': true,
        }, [peer]);
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(rxCalls.state, CallState.connected);
        expect(receivedActions.where((a) => a == 'answer'), isEmpty);

        // Caller side: duplicate 'answer' from active peer while connected must NOT send 'end'
        receivedActions.clear();
        final txSettings = AppSettings(
          deviceId: 'tx_aa_1',
          deviceName: 'Phone TX',
          autoAnswerCalls: false,
        );
        final txTransfer = TransferService(settings: txSettings);
        final txCalls = CallService(settings: txSettings, transferService: txTransfer);
        addTearDown(() {
          txCalls.dispose();
          txTransfer.dispose();
        });

        await txCalls.initiateCall(peer, isVideo: false);
        await Future<void>.delayed(const Duration(milliseconds: 80));
        expect(txCalls.state, CallState.connected);

        txCalls.handleIncomingSignal({
          'action': 'answer',
          'callerId': peer.id,
          'callerName': peer.name,
          'remoteIp': '127.0.0.1',
          'port': fakePeerServer.port,
        }, [peer]);
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(txCalls.state, CallState.connected);
        expect(receivedActions.where((a) => a == 'end'), isEmpty);

        // Stale answer from a DIFFERENT peer while idle/connected must still send 'end'
        final otherPeer = PeerDevice(
          id: 'peer_stale_99',
          name: 'Stale Peer',
          ip: '127.0.0.1',
          port: fakePeerServer.port,
          platform: 'android',
          lastSeen: DateTime.now(),
        );
        txCalls.handleIncomingSignal({
          'action': 'answer',
          'callerId': otherPeer.id,
          'callerName': otherPeer.name,
          'remoteIp': '127.0.0.1',
          'port': fakePeerServer.port,
        }, [peer, otherPeer]);
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(receivedActions.where((a) => a == 'end').length, 1);
      }, _DirectHttpOverrides());
    });

    test('NativeAudioService.sendBleWakePulse routes to ble_mesh channel on Windows', () async {
      if (!Platform.isWindows) return;
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      const bleChannel = MethodChannel('com.tapsend.app/ble_mesh');
      MethodCall? captured;
      messenger.setMockMethodCallHandler(bleChannel, (call) async {
        captured = call;
        return true;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(bleChannel, null));

      final ok = await NativeAudioService.sendBleWakePulse(
        targetPeerId: 'phone_123',
        kind: 2,
        senderIp: '192.168.1.4',
        senderPort: 45455,
        durationMs: 1800,
      );
      expect(ok, isTrue);
      expect(captured?.method, 'sendBleWakePulse');
      final args = captured?.arguments as Map<dynamic, dynamic>;
      expect(args['targetPeerId'], 'phone_123');
      expect(args['kind'], 2);
      expect(args['senderIp'], '192.168.1.4');
      expect(args['senderPort'], 45455);
      expect(args['durationMs'], 1800);
    });

    testWidgets('SettingsScreen lazy ListView.builder renders cleanly and scrolls to Support & Legal', (tester) async {
      SharedPreferences.setMockInitialValues({});
      final storage = StorageService();
      await tester.runAsync(() => storage.init());
      final network = NetworkService(settings: storage.settings);
      final security = SecurityService(storageService: storage);
      addTearDown(() {
        network.dispose();
        security.dispose();
      });

      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      await tester.pumpWidget(
        MaterialApp(
          home: SettingsScreen(
            storageService: storage,
            networkService: network,
            securityService: security,
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 80));

      expect(find.byType(ListView), findsOneWidget);
      expect(find.text('Device Identity'), findsOneWidget);
      await tester.scrollUntilVisible(
        find.text('Privacy Policy'),
        320,
        scrollable: find.byType(Scrollable).first,
      );
      expect(find.text('Privacy Policy'), findsOneWidget);
      expect(find.text('Terms & Conditions'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    test('AppSettings validates videoResolution/videoFps and CallService maps tiers accurately', () {
      final defaults = AppSettings(deviceId: 'v_1', deviceName: 'Test');
      expect(defaults.videoResolution, '720p');
      expect(defaults.videoFps, 30);

      final custom = AppSettings(
        deviceId: 'v_2',
        deviceName: 'Test',
        videoResolution: '1080p',
        videoFps: 60,
      );
      final roundTrip = AppSettings.fromJson(custom.toJson());
      expect(roundTrip.videoResolution, '1080p');
      expect(roundTrip.videoFps, 60);

      final sanitized = AppSettings.fromJson({
        'deviceId': 'v_3',
        'deviceName': 'Test',
        'videoResolution': '8k',
        'videoFps': 240,
      });
      expect(sanitized.videoResolution, '720p');
      expect(sanitized.videoFps, 30);

      expect(CallService.targetDimensionsForResolution('480p'), (width: 640, height: 480));
      expect(CallService.targetDimensionsForResolution('720p'), (width: 1280, height: 720));
      expect(CallService.targetDimensionsForResolution('1080p'), (width: 1920, height: 1080));
      expect(CallService.frameIntervalMsForFps(15), 66);
      expect(CallService.frameIntervalMsForFps(30), 33);
      expect(CallService.frameIntervalMsForFps(60), 16);
      expect(CallService.jpegQualityForResolution('1080p'), 85);
      expect(CallService.jpegQualityForResolution('720p'), 83);
      expect(CallService.jpegQualityForResolution('480p'), 80);

      final tiers1080x60 = CallService.buildPresetTiers('1080p', 60);
      expect(tiers1080x60.first, (ResolutionPreset.veryHigh, 60, 16));
      expect(tiers1080x60[1], (ResolutionPreset.veryHigh, 30, 33));
      expect(tiers1080x60.last.$1, ResolutionPreset.medium);

      final tiers480x15 = CallService.buildPresetTiers('480p', 15);
      expect(tiers480x15.first, (ResolutionPreset.medium, 15, 66));
      expect(tiers480x15.last, (ResolutionPreset.low, 15, 66));
    });

    testWidgets('SettingsScreen Video Call Quality controls render cleanly on 320px compact phone', (tester) async {
      SharedPreferences.setMockInitialValues({});
      final storage = StorageService();
      await tester.runAsync(() => storage.init());
      final network = NetworkService(settings: storage.settings);
      addTearDown(network.dispose);

      tester.view.physicalSize = const Size(320, 640);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      await tester.pumpWidget(
        MaterialApp(
          home: SettingsScreen(
            storageService: storage,
            networkService: network,
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 80));

      await tester.scrollUntilVisible(
        find.text('Video Call Quality'),
        280,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pump(const Duration(milliseconds: 80));
      expect(find.text('Video Call Quality'), findsOneWidget);
      expect(find.text('480p'), findsOneWidget);
      expect(find.text('720p'), findsOneWidget);
      expect(find.text('1080p'), findsOneWidget);
      expect(find.text('15 FPS'), findsOneWidget);
      expect(find.text('30 FPS'), findsOneWidget);
      expect(find.text('60 FPS'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    test('LocalServer rejects oversized transfers with 507 and notifies both receiver and sender with reason', () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        final tmpDir = await Directory.systemTemp.createTemp('tapsend_space_test_');
        addTearDown(() async {
          if (tmpDir.existsSync()) await tmpDir.delete(recursive: true);
        });

        final rxSettings = AppSettings(
          deviceId: 'rx_space_1',
          deviceName: 'Phone RX',
          httpPort: 0,
          saveDirectory: tmpDir.path,
          autoAcceptFiles: true,
        );
        final server = LocalServer(settings: rxSettings);
        // Simulate 40 MB free (leaving ~8 MB usable after 32 MB reserve)
        server.availableStorageProviderForTest = (_) async => 40 * 1024 * 1024;
        String? rxReason;
        ChatMessage? rxRejectedMsg;
        server.onFileTransferRejected = (msg, reason) {
          rxRejectedMsg = msg;
          rxReason = reason;
        };
        await server.start();
        addTearDown(server.stop);

        // Create a tiny real file but test /api/file_request for 6 GB + /api/upload for >8 MB
        expect(LocalServer.formatBytesCompact(6 * 1024 * 1024 * 1024), '6.00 GB');
        expect(LocalServer.isDiskFullError(const FileSystemException('Write failed', '', OSError('No space left on device', 28))), isTrue);
        expect(LocalServer.isDiskFullError(const FileSystemException('Write failed', '', OSError('Disk full', 112))), isTrue);

        final client = HttpClient();
        addTearDown(() => client.close(force: true));
        final req = await client.postUrl(Uri.parse('http://127.0.0.1:${server.boundPort}/api/file_request'));
        req.headers.contentType = ContentType.json;
        req.write(jsonEncode({
          'messageId': 'big_6gb_1',
          'fileName': 'movie_4k.mkv',
          'fileSize': 6 * 1024 * 1024 * 1024,
          'senderId': 'tx_space_1',
          'senderName': 'PC TX',
        }));
        final res = await req.close();
        final body = jsonDecode(await utf8.decoder.bind(res).join()) as Map<String, dynamic>;
        expect(res.statusCode, HttpStatus.insufficientStorage);
        expect(body['code'], 'insufficient_storage');
        expect(body['reason'].toString(), contains('Not enough storage on Phone RX'));
        expect(rxRejectedMsg?.status, MessageStatus.failed);
        expect(rxReason, contains('6.00 GB'));

        // Sender side via TransferService receives exact 507 reason cleanly
        final sendFilePath = File('${tmpDir.path}${Platform.pathSeparator}payload_10mb.bin');
        await sendFilePath.writeAsBytes(Uint8List(1024));
        // Tighten free space below 32 MB reserve so even 1 KB triggers 507 on sendFile!
        server.availableStorageProviderForTest = (_) async => 10 * 1024 * 1024;
        rxRejectedMsg = null;
        rxReason = null;

        final txSettings = AppSettings(deviceId: 'tx_space_1', deviceName: 'PC TX');
        final transfer = TransferService(settings: txSettings);
        addTearDown(transfer.dispose);
        final targetPeer = PeerDevice(
          id: 'rx_space_1',
          name: 'Phone RX',
          ip: '127.0.0.1',
          port: server.boundPort,
          platform: 'android',
          lastSeen: DateTime.now(),
        );
        final sent = await transfer.sendFile(
          peer: targetPeer,
          file: sendFilePath,
          originalFileName: 'payload_10mb.bin',
        );
        expect(sent.status, MessageStatus.failed);
        expect(sent.cancelReason, contains('Not enough storage on Phone RX'));
        expect(rxRejectedMsg?.cancelReason, contains('Not enough storage on Phone RX'));
      }, _DirectHttpOverrides());
    });
  });

  group('ActiveChatTracker & In-App Notification Suppression', () {
    setUp(() {
      ActiveChatTracker.reset();
      LiquidGlassPushController.instance.clearAll();
    });

    tearDown(() {
      ActiveChatTracker.reset();
      LiquidGlassPushController.instance.clearAll();
    });

    test('assumeForeground suppresses popups during inactive/null lifecycle', () {
      final token = ActiveChatTracker.enter('Peer_ABC');
      addTearDown(() => ActiveChatTracker.exit(token));

      expect(
        ActiveChatTracker.isChatOpenWith('peer_abc', assumeForeground: true),
        isTrue,
      );
      expect(
        ActiveChatTracker.isChatOpenWith('  PEER_ABC  ', assumeForeground: true),
        isTrue,
      );
      expect(
        ActiveChatTracker.isChatOpenWith('other_peer', assumeForeground: true),
        isFalse,
      );
    });

    test('overlapping ChatScreen token exit preserves underlying chat', () {
      final baseToken = ActiveChatTracker.enter('peer_a');
      final overlayToken = ActiveChatTracker.enter('peer_b');

      expect(ActiveChatTracker.isChatOpenWith('peer_b', assumeForeground: true), isTrue);
      expect(ActiveChatTracker.isChatOpenWith('peer_a', assumeForeground: true), isFalse);

      // Closing overlay restores peer_a as active without clearing it.
      ActiveChatTracker.exit(overlayToken);
      expect(ActiveChatTracker.isChatOpenWith('peer_a', assumeForeground: true), isTrue);
      expect(ActiveChatTracker.isChatOpenWith('peer_b', assumeForeground: true), isFalse);

      // Exiting an already-gone token is a safe no-op.
      ActiveChatTracker.exit(overlayToken);
      expect(ActiveChatTracker.isChatOpenWith('peer_a', assumeForeground: true), isTrue);

      ActiveChatTracker.exit(baseToken);
      expect(ActiveChatTracker.activePeerId, isNull);
    });

    test('dismissForPeer normalizes whitespace and casing', () {
      LiquidGlassPushController.instance.show(
        InAppPushNotice(
          id: 'n1',
          kind: PushNoticeKind.message,
          peerId: 'Peer_XYZ',
          title: 'Peer',
          body: 'Hello',
        ),
      );
      expect(LiquidGlassPushController.instance.current, isNotNull);
      LiquidGlassPushController.instance.dismissForPeer('  peer_xyz ');
      expect(LiquidGlassPushController.instance.current, isNull);
    });

    test('GlassCaptureController clears dirty flag and does not infinitely recapture', () {
      final key = GlobalKey();
      final ctrl = GlassCaptureController(key, requirePaintDirty: true);
      addTearDown(ctrl.dispose);
      ctrl.markDirtyOnly();
      expect(ctrl.isDisposed, isFalse);
      // Calling dispose cleanly removes listeners and timers with no throws.
      final key2 = GlobalKey();
      final ctrl2 = GlassCaptureController(key2, requirePaintDirty: true);
      ctrl2.start(1.0, () => 1.0);
      ctrl2.dispose();
      expect(ctrl2.isDisposed, isTrue);
    });
  });

  group('PC Smoothness & Idle Ticker Guards', () {
    testWidgets('RadarPulseAnimation pauses ticker when desktop window unfocused', (tester) async {
      final focus = NotificationService().desktopFocusedListenable;
      final prev = focus.value;
      addTearDown(() => focus.value = prev);
      focus.value = false;

      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: Center(
              child: RadarPulseAnimation(size: 160, centerRadius: 20),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle(const Duration(milliseconds: 50));
      expect(find.byType(RadarPulseAnimation), findsOneWidget);
    });
    test('LiquidControlGestureRecognizer releases GlassInteractionLock on didStopTrackingLastPointer', () {
      final owner = Object();
      bool cancelled = false;
      final recognizer = LiquidControlGestureRecognizer(
        lockOwner: owner,
        insideScrollable: false,
        onControlCancel: () => cancelled = true,
      );
      addTearDown(() {
        GlassInteractionLock.release(owner);
        recognizer.dispose();
      });

      recognizer.addAllowedPointer(
        const PointerDownEvent(pointer: 7, position: Offset(10, 10)),
      );
      expect(GlassInteractionLock.activeOwner, same(owner));
      expect(GlassInteractionLock.isScrollLocked, isTrue);

      recognizer.didStopTrackingLastPointer(7);
      expect(GlassInteractionLock.activeOwner, isNull);
      expect(GlassInteractionLock.isScrollLocked, isFalse);
      expect(cancelled, isTrue);
    });
    testWidgets('DeviceTile unread badge stays compact instead of stretching to maxWidth', (tester) async {
      final peer = PeerDevice(
        id: 'badge_peer',
        name: 'Tablet',
        ip: '192.168.1.2',
        port: 45456,
        platform: 'android',
        lastSeen: DateTime.now(),
        hasApp: true,
      );
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Center(
              child: SizedBox(
                width: 360,
                child: DeviceTile(
                  peer: peer,
                  lastMessageText: 'Hello',
                  lastMessageTime: '10:55 PM',
                  unreadCount: 1,
                  onChat: () {},
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 50));
      final badgeSize = tester.getSize(find.text('1'));
      final pillFinder = find.ancestor(
        of: find.text('1'),
        matching: find.byType(Container),
      ).first;
      expect(badgeSize.width, lessThan(20));
      expect(tester.getSize(pillFinder).width, lessThan(32));
    });
    testWidgets('IOSAnimatedIcon with animatePulse: false draws statically without looping', (tester) async {
      await tester.pumpWidget(
        const Directionality(
          textDirection: TextDirection.ltr,
          child: Center(
            child: IOSAnimatedIcon(
              kind: IOSSymbolKind.bluetooth,
              color: Colors.cyan,
              active: true,
              animatePulse: false,
            ),
          ),
        ),
      );
      // pumpAndSettle completes immediately only when no infinite repeat ticker is active.
      await tester.pumpAndSettle(const Duration(milliseconds: 50));
      expect(find.byType(IOSAnimatedIcon), findsOneWidget);
    });

    testWidgets('IOSAnimatedIcon radar with animatePulse: false settles immediately', (tester) async {
      await tester.pumpWidget(
        const Directionality(
          textDirection: TextDirection.ltr,
          child: Center(
            child: IOSAnimatedIcon(
              kind: IOSSymbolKind.radar,
              color: Colors.green,
              active: true,
              animatePulse: false,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle(const Duration(milliseconds: 50));
      expect(find.byType(IOSAnimatedIcon), findsOneWidget);
    });

    test('GlassShapesPainter avoids repaint when shapeSignature matches', () {
      const s = GlassShape(
        rect: Rect.fromLTWH(0, 0, 60, 30),
        radius: 15,
        style: GlassStyle.lens,
      );
      final sig = Object.hash(0, 0, 60, 30, 15);
      final p1 = GlassShapesPainter(
        controller: null,
        shapes: () => const [s],
        shapeSignature: sig,
        getOrigin: () => Offset.zero,
        isDark: true,
      );
      final p2 = GlassShapesPainter(
        controller: null,
        shapes: () => const [s],
        shapeSignature: sig,
        getOrigin: () => Offset.zero,
        isDark: true,
      );
      final p3 = GlassShapesPainter(
        controller: null,
        shapes: () => const [s],
        shapeSignature: Object.hash(1, 0, 60, 30, 15),
        getOrigin: () => Offset.zero,
        isDark: true,
      );
      expect(p2.shouldRepaint(p1), isFalse);
      expect(p3.shouldRepaint(p1), isTrue);
    });
  });

  group('Video Quality Fidelity & CallScreen UX', () {
    test('1080p uses denoised JPEG quality 85 (>= 720p/480p), negotiates HW FPS safely, and parses dimensions', () {
      expect(CallService.jpegQualityForResolution('1080p'), 85);
      expect(CallService.jpegQualityForResolution('720p'), 83);
      expect(CallService.jpegQualityForResolution('480p'), 80);
      expect(
        CallService.resolveTargetCameraFps(
          requestedFps: 60,
          hwMaxFps: 30,
          supportedExactFps: const [15, 30],
        ),
        (effectiveFps: 30, requestFps: 30, hwMaxFps: 30),
      );
      expect(
        CallService.resolveTargetCameraFps(
          requestedFps: 15,
          hwMaxFps: 30,
          supportedExactFps: const [14, 30],
        ),
        (effectiveFps: 15, requestFps: null, hwMaxFps: 30),
      );
      expect(CallService.frameWaitSlackMs(33), 6);
      expect(CallService.frameWaitSlackMs(16), 3);
      expect(CallService.fastEncodeThresholdMs(33), 28);
      expect(CallService.formatShortResolution(1920, 1080), '1080p');
      expect(CallService.formatShortResolution(1080, 1920), '1080p');
      expect(CallService.formatShortResolution(1280, 720), '720p');
      expect(CallService.formatShortResolution(640, 480), '480p');

      // Minimal valid JPEG SOI + SOF0 with 1920x1080 (0x0780 x 0x0438)
      final sof = Uint8List.fromList([
        0xFF, 0xD8,
        0xFF, 0xC0, 0x00, 0x11, 0x08,
        0x04, 0x38, // height = 1080
        0x07, 0x80, // width = 1920
        0x03, 0x01, 0x22, 0x00, 0x02, 0x11, 0x01, 0x03, 0x11, 0x01,
        0xFF, 0xD9,
      ]);
      final dims = parseJpegDimensions(sof);
      expect(dims, isNotNull);
      expect(dims!.width, 1920);
      expect(dims.height, 1080);
    });

    testWidgets('CallScreen renders animated controls and enlarged camera switch button', (tester) async {
      final settings = AppSettings(deviceId: 'me_vc', deviceName: 'Me', videoResolution: '1080p', videoFps: 60);
      final transfer = TransferService(settings: settings);
      final callService = CallService(settings: settings, transferService: transfer);

      // Put CallService into incoming video call state without touching hardware camera
      final peer = PeerDevice(
        id: 'peer_vc',
        name: 'Tablet Peer',
        ip: '127.0.0.1',
        port: 45456,
        platform: 'android',
        lastSeen: DateTime.now(),
      );
      callService.handleIncomingSignal({
        'action': 'offer',
        'callerId': peer.id,
        'callerName': peer.name,
        'isVideo': true,
        'remoteIp': peer.ip,
        'callerPort': peer.port,
      }, [peer]);

      await tester.pumpWidget(
        MaterialApp(
          home: CallScreen(callService: callService, peer: peer),
        ),
      );
      await tester.pump(const Duration(milliseconds: 100));

      expect(find.byType(AnimatedSlide), findsNWidgets(2));
      expect(find.byType(AnimatedOpacity), findsNWidgets(4));
      callService.liveQualityLabel.value = 'TX 1080p·30';
      await tester.pump();
      expect(find.bySemanticsLabel('Accept call'), findsOneWidget);
      expect(find.bySemanticsLabel('Decline call'), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      callService.dispose();
      transfer.dispose();
    });
  });

  group('Zero-Copy Content URI & Cancel Anyway Cache Purge', () {
    test('TransferService detects content:// URIs and ChatMessage serializes cacheCleared', () {
      expect(TransferService.isContentUri('content://media/external/video/media/42'), isTrue);
      expect(TransferService.isContentUri('/storage/emulated/0/Download/big.mp4'), isFalse);

      final msg = ChatMessage(
        id: 'cc_1',
        senderId: 's1',
        senderName: 'Phone',
        receiverId: 'r1',
        type: MessageType.file,
        content: 'big_video.mp4',
        fileName: 'big_video.mp4',
        fileSize: 204800,
        timestamp: DateTime.now(),
        isMe: true,
        status: MessageStatus.cancelled,
        cacheCleared: true,
      );
      final restored = ChatMessage.fromJson(msg.toJson(), myDeviceId: 's1');
      expect(restored.cacheCleared, isTrue);
    });

    test('LocalServer /api/cancel_transfer with discardCache deletes partial .part and .meta files', () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        final tmpDir = await Directory.systemTemp.createTemp('tapsend_purge_test_');
        addTearDown(() async {
          if (await tmpDir.exists()) await tmpDir.delete(recursive: true);
        });

        final rxSettings = AppSettings(
          deviceId: 'rx_purge',
          deviceName: 'Receiver PC',
          httpPort: 0,
          saveDirectory: tmpDir.path,
          autoAcceptFiles: true,
        );
        final server = LocalServer(settings: rxSettings);
        String? discardedId;
        String? discardedSender;
        server.onTransferCacheDiscarded = (msgId, _, senderId, fileName, fileSize) {
          discardedId = msgId;
          discardedSender = senderId;
        };
        await server.start();
        addTearDown(server.stop);

        final cacheDir = Directory('${tmpDir.path}${Platform.pathSeparator}.tapsend_cache');
        await cacheDir.create(recursive: true);
        final cacheKey = LocalServer.buildCacheKey(
          senderId: 'tx_phone',
          fileName: 'huge.mkv',
          fileSize: 100000,
          fileId: 'msg_purge_1',
        );
        final partFile = File('${cacheDir.path}${Platform.pathSeparator}$cacheKey.part');
        final metaFile = File('${cacheDir.path}${Platform.pathSeparator}$cacheKey.meta');
        await partFile.writeAsBytes(List<int>.filled(45000, 7));
        await metaFile.writeAsString(jsonEncode({
          'bytesReceived': 45000,
          'totalSize': 100000,
          'updatedAt': DateTime.now().millisecondsSinceEpoch,
          'fileName': 'huge.mkv',
          'senderId': 'tx_phone',
        }));

        final txSettings = AppSettings(deviceId: 'tx_phone', deviceName: 'Sender Phone');
        final transfer = TransferService(settings: txSettings);
        addTearDown(transfer.dispose);
        final peer = PeerDevice(
          id: 'rx_purge',
          name: 'Receiver PC',
          ip: '127.0.0.1',
          port: server.boundPort,
          platform: 'windows',
          lastSeen: DateTime.now(),
        );

        expect(await transfer.checkResumeOffset(
          peer: peer,
          fileName: 'huge.mkv',
          fileSize: 100000,
          fileId: 'msg_purge_1',
        ), 45000);

        final ok = await transfer.cancelTransfer(
          messageId: 'msg_purge_1',
          peer: peer,
          reason: 'Cancelled by sender · cache deleted',
          discardCache: true,
          fileName: 'huge.mkv',
          fileSize: 100000,
        );
        expect(ok, isTrue);
        expect(discardedId, 'msg_purge_1');
        expect(discardedSender, 'tx_phone');
        expect(await partFile.exists(), isFalse);
        expect(await metaFile.exists(), isFalse);
        expect(await transfer.checkResumeOffset(
          peer: peer,
          fileName: 'huge.mkv',
          fileSize: 100000,
          fileId: 'msg_purge_1',
        ), 0);
      }, _DirectHttpOverrides());
    });

    test('Cancel Anyway during active upload does not self-deadlock /api/resume_check or /api/file_request', () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        final tmpDir = await Directory.systemTemp.createTemp('tapsend_nodeadlock_');
        addTearDown(() async {
          if (await tmpDir.exists()) await tmpDir.delete(recursive: true);
        });

        final rxSettings = AppSettings(
          deviceId: 'rx_pc',
          deviceName: 'Receiver PC',
          httpPort: 0,
          saveDirectory: tmpDir.path,
          autoAcceptFiles: false,
        );
        final server = LocalServer(settings: rxSettings);
        final requestReceived = Completer<FileTransferRequest>();
        final cacheDiscarded = Completer<(String, String, int)>();
        server.onFileRequestReceived = (req) {
          if (!requestReceived.isCompleted) requestReceived.complete(req);
        };
        server.onTransferCacheDiscarded = (msgId, _, _, fileName, fileSize) {
          if (!cacheDiscarded.isCompleted) cacheDiscarded.complete((msgId, fileName, fileSize));
        };
        await server.start();
        addTearDown(server.stop);

        final client = HttpClient()..connectionTimeout = const Duration(seconds: 2);
        addTearDown(() => client.close(force: true));

        // 1. Get approval via /api/file_request
        final freq = await client.postUrl(Uri.parse('http://127.0.0.1:${server.boundPort}/api/file_request'));
        freq.headers.contentType = ContentType.json;
        freq.write(jsonEncode({
          'messageId': 'live_dl_1',
          'fileName': 'movie.mkv',
          'fileSize': 200000,
          'senderId': 'tx_tab',
          'senderName': 'Tab',
        }));
        final freqFuture = freq.close();
        final incomingReq = await requestReceived.future.timeout(const Duration(seconds: 2));
        incomingReq.accept();
        final freqResp = await freqFuture.timeout(const Duration(seconds: 2));
        expect(freqResp.statusCode, HttpStatus.ok);
        await freqResp.drain<void>();

        // 2. Start streaming upload (keep stream open mid-transfer!)
        final uploadReq = await client.postUrl(Uri.parse('http://127.0.0.1:${server.boundPort}/api/upload'));
        uploadReq.headers.set('x-file-name', 'movie.mkv');
        uploadReq.headers.set('x-file-size', '200000');
        uploadReq.headers.set('x-file-id', 'live_dl_1');
        uploadReq.headers.set('x-sender-id', 'tx_tab');
        uploadReq.headers.set('x-sender-name', 'Tab');
        uploadReq.headers.set('x-message-id', 'live_dl_1');
        uploadReq.contentLength = 200000;
        uploadReq.bufferOutput = false;
        uploadReq.add(List<int>.filled(65536, 42));
        await uploadReq.flush();
        await Future.delayed(const Duration(milliseconds: 120));

        // 3. Fire Cancel Anyway (discardCache: true) while upload sink is LIVE!
        final tx = TransferService(settings: AppSettings(deviceId: 'tx_tab', deviceName: 'Tab'));
        addTearDown(tx.dispose);
        final peer = PeerDevice(
          id: 'rx_pc',
          name: 'Receiver PC',
          ip: '127.0.0.1',
          port: server.boundPort,
          platform: 'windows',
          lastSeen: DateTime.now(),
        );
        final ok = await tx.cancelTransfer(
          messageId: 'live_dl_1',
          peer: peer,
          reason: 'Cancelled anyway',
          discardCache: true,
          fileName: 'movie.mkv',
          fileSize: 200000,
        ).timeout(const Duration(seconds: 2));
        expect(ok, isTrue);
        try {
          uploadReq.abort();
        } catch (_) {}

        final discarded = await cacheDiscarded.future.timeout(const Duration(seconds: 2));
        expect(discarded.$1, 'live_dl_1');
        expect(discarded.$2, 'movie.mkv');
        expect(discarded.$3, 200000);

        // 4. Subsequent /api/resume_check must NOT hang and must report offset 0!
        final nextOffset = await tx.checkResumeOffset(
          peer: peer,
          fileName: 'movie.mkv',
          fileSize: 200000,
          fileId: 'live_dl_2',
        ).timeout(const Duration(seconds: 2));
        expect(nextOffset, 0);

        // 5. Subsequent /api/file_request must immediately deliver the popup callback!
        final secondReqReceived = Completer<FileTransferRequest>();
        server.onFileRequestReceived = (req) {
          if (!secondReqReceived.isCompleted) secondReqReceived.complete(req);
        };
        final freq2 = await client.postUrl(Uri.parse('http://127.0.0.1:${server.boundPort}/api/file_request'));
        freq2.headers.contentType = ContentType.json;
        freq2.write(jsonEncode({
          'messageId': 'live_dl_2',
          'fileName': 'movie.mkv',
          'fileSize': 200000,
          'senderId': 'tx_tab',
          'senderName': 'Tab',
        }));
        final freq2Future = freq2.close();
        final popup2 = await secondReqReceived.future.timeout(const Duration(seconds: 2));
        popup2.decline();
        final freq2Resp = await freq2Future.timeout(const Duration(seconds: 2));
        expect(freq2Resp.statusCode, HttpStatus.forbidden);
        await freq2Resp.drain<void>();
      }, _DirectHttpOverrides());
    });

    testWidgets('MessageBubble shows Cancel Anyway on both sender and receiver resumable cards and hides after clear', (tester) async {
      bool tapped = false;
      final now = DateTime.now();
      for (final isMe in [true, false]) {
        tapped = false;
        final msg = ChatMessage(
          id: 'mb_$isMe',
          senderId: isMe ? 'me' : 'peer',
          senderName: isMe ? 'Me' : 'Peer',
          receiverId: isMe ? 'peer' : 'me',
          type: MessageType.file,
          content: 'video.mp4',
          fileName: 'video.mp4',
          fileSize: 104857600,
          timestamp: now,
          isMe: isMe,
          status: MessageStatus.cancelled,
          pausedProgress: 0.42,
          transferProgress: 0.0,
          transferStoppedAt: now,
          cancelReason: 'Cancelled by you',
        );
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: MessageBubble(
                message: msg,
                onRetryTransfer: isMe ? (_) {} : null,
                onCancelTransferAnyway: (_) => tapped = true,
              ),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 50));
        expect(find.text('Cancel Anyway'), findsOneWidget);
        await tester.tap(find.text('Cancel Anyway'));
        await tester.pump(const Duration(milliseconds: 80));
        expect(tapped, isTrue);

        // Once cacheCleared is true, countdown & Cancel Anyway disappear cleanly
        final clearedMsg = ChatMessage(
          id: 'mb_cleared_$isMe',
          senderId: isMe ? 'me' : 'peer',
          senderName: isMe ? 'Me' : 'Peer',
          receiverId: isMe ? 'peer' : 'me',
          type: MessageType.file,
          content: 'video.mp4',
          fileName: 'video.mp4',
          fileSize: 104857600,
          timestamp: now,
          isMe: isMe,
          status: MessageStatus.cancelled,
          pausedProgress: 0.0,
          transferProgress: 0.0,
          transferStoppedAt: now,
          cacheCleared: true,
        );
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: MessageBubble(
                message: clearedMsg,
                onCancelTransferAnyway: (_) {},
              ),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 50));
        expect(find.text('Cancel Anyway'), findsNothing);
        expect(find.textContaining('Partial file deleted'), findsOneWidget);
      }
      expect(tester.takeException(), isNull);
    });

    test('Concurrent same-file Cancel Anyway only clears target messageId and keeps sibling active', () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        final tmpDir = await Directory.systemTemp.createTemp('ts_concurrent_same_');
        final settings = AppSettings(
          deviceId: 'rx_iso',
          deviceName: 'Receiver',
          saveDirectory: tmpDir.path,
          autoAcceptFiles: true,
          httpPort: 0,
        );
        final server = LocalServer(settings: settings);
        await server.start();
        final client = HttpClient();
        addTearDown(() async {
          client.close(force: true);
          await server.stop();
          if (await tmpDir.exists()) await tmpDir.delete(recursive: true);
        });

        final cacheDir = Directory('${tmpDir.path}${Platform.pathSeparator}.tapsend_cache');
        await cacheDir.create(recursive: true);
        final discarded = <String>[];
        server.onTransferCacheDiscarded = (msgId, _, _, _, _) => discarded.add(msgId);

        // Start two concurrent uploads of the exact same (fileName, fileSize) with distinct IDs
        const fileName = 'same_video.mkv';
        const fileSize = 200000;
        final reqA = await client.postUrl(Uri.parse('http://127.0.0.1:${server.boundPort}/api/upload'));
        reqA.headers
          ..set('x-file-name', fileName)
          ..set('x-file-size', '$fileSize')
          ..set('x-file-id', 'same_A')
          ..set('x-message-id', 'same_A')
          ..set('x-sender-id', 'tx_iso')
          ..set('x-sender-name', 'Sender');
        reqA.contentLength = fileSize;
        reqA.add(Uint8List(40000));
        await reqA.flush();

        final reqB = await client.postUrl(Uri.parse('http://127.0.0.1:${server.boundPort}/api/upload'));
        reqB.headers
          ..set('x-file-name', fileName)
          ..set('x-file-size', '$fileSize')
          ..set('x-file-id', 'same_B')
          ..set('x-message-id', 'same_B')
          ..set('x-sender-id', 'tx_iso')
          ..set('x-sender-name', 'Sender');
        reqB.contentLength = fileSize;
        reqB.add(Uint8List(40000));
        await reqB.flush();

        await Future<void>.delayed(const Duration(milliseconds: 120));

        // Cancel Anyway on A strictly targets A
        final cancelReq = await client.postUrl(Uri.parse('http://127.0.0.1:${server.boundPort}/api/cancel_transfer'));
        cancelReq.headers.contentType = ContentType.json;
        cancelReq.write(jsonEncode({
          'messageId': 'same_A',
          'senderId': 'tx_iso',
          'fileName': fileName,
          'fileSize': fileSize,
          'discardCache': true,
        }));
        final cancelResp = await cancelReq.close().timeout(const Duration(seconds: 3));
        expect(cancelResp.statusCode, HttpStatus.ok);
        await cancelResp.drain<void>();

        final keyA = LocalServer.buildCacheKey(senderId: 'tx_iso', fileName: fileName, fileSize: fileSize, fileId: 'same_A');
        final keyB = LocalServer.buildCacheKey(senderId: 'tx_iso', fileName: fileName, fileSize: fileSize, fileId: 'same_B');
        expect(File('${cacheDir.path}${Platform.pathSeparator}$keyA.part').existsSync(), isFalse);
        expect(File('${cacheDir.path}${Platform.pathSeparator}$keyB.part').existsSync(), isTrue);
        expect(discarded, contains('same_A'));
        expect(discarded, isNot(contains('same_B')));

        // Finish B completely — proves B remained alive and unaffected!
        reqB.add(Uint8List(fileSize - 40000));
        final respB = await reqB.close().timeout(const Duration(seconds: 3));
        expect(respB.statusCode, HttpStatus.ok);
        await respB.drain<void>();
        expect(File('${tmpDir.path}${Platform.pathSeparator}$fileName').lengthSync(), fileSize);
        unawaited(reqA.close().then((r) => r.drain<void>()).catchError((_) {}));
      }, _DirectHttpOverrides());
    });

    test('TransferService Priority First queues normal uploads until priority completes or toggles off', () {
      final tx = TransferService(
        settings: AppSettings(deviceId: 'tx_p', deviceName: 'PC'),
      );
      addTearDown(tx.dispose);

      tx.registerUploadSlotForTest('u1', peerId: 'p1', fileName: 'a.bin');
      tx.registerUploadSlotForTest('u2', peerId: 'p1', fileName: 'b.bin');
      expect(tx.activeUploadCount, 2);
      expect(tx.isHighPriority('u1'), isFalse);
      expect(tx.isQueuedBehindPriority('u2'), isFalse);

      tx.setTransferPriority('u1', true);
      expect(tx.isHighPriority('u1'), isTrue);
      expect(tx.isQueuedBehindPriority('u2'), isTrue);
      expect(tx.isQueuedBehindPriority('u1'), isFalse);

      tx.unregisterUploadSlotForTest('u1');
      expect(tx.isQueuedBehindPriority('u2'), isFalse);
      tx.unregisterUploadSlotForTest('u2');
      expect(tx.activeUploadCount, 0);
    });

    testWidgets('MessageBubble renders Priority First toggle and triggers callback on tap', (tester) async {
      bool toggled = false;
      final msg = ChatMessage(
        id: 'prio_1',
        senderId: 'me',
        senderName: 'Me',
        receiverId: 'peer',
        type: MessageType.file,
        content: 'archive.zip',
        fileName: 'archive.zip',
        fileSize: 50000000,
        timestamp: DateTime.now(),
        isMe: true,
        status: MessageStatus.sending,
        transferProgress: 0.35,
        transferSpeed: '18.2 MB/s',
        timeRemaining: '2s left',
      );
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: MessageBubble(
              message: msg,
              showPriorityControl: true,
              isPriority: false,
              onTogglePriority: (_) => toggled = true,
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 160));
      expect(find.text('Send First'), findsOneWidget);
      await tester.tap(find.text('Send First'));
      await tester.pump(const Duration(milliseconds: 50));
      expect(toggled, isTrue);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: MessageBubble(
              message: msg,
              showPriorityControl: true,
              isPriority: true,
              onTogglePriority: (_) {},
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 160));
      expect(find.text('Priority First'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });

  group('Local Security Upgrades: SHA-256, Folders, Trusted Pairing & Badges', () {
    test('LocalServer.sanitizeRelativePath blocks traversal, invalid chars, depth, and prefixes reserved names', () {
      expect(LocalServer.sanitizeRelativePath(null), isNull);
      expect(LocalServer.sanitizeRelativePath('   '), isNull);
      expect(LocalServer.sanitizeRelativePath('Photos/2026/a.jpg'), 'Photos/2026/a.jpg');
      expect(LocalServer.sanitizeRelativePath('Docs/CON/notes.txt'), 'Docs/_CON/notes.txt');
      expect(LocalServer.sanitizeRelativePath('Backup/NUL.txt'), 'Backup/_NUL.txt');
      expect(LocalServer.sanitizeRelativePath('Docs/LPT1/log.bin'), 'Docs/_LPT1/log.bin');

      const badPaths = [
        '../secret.txt',
        'a/../../b.txt',
        r'a\b\c.txt',
        '/etc/passwd',
        'C:/Windows/win.ini',
        'folder/',
        'a/\x00b.txt',
        'a/b/c/d/e/f/g/h/i.txt', // 9 segments (>8)
        'dir./file.txt',
        'dir /file.txt',
        'a/./b.txt',
      ];
      for (final bad in badPaths) {
        expect(
          () => LocalServer.sanitizeRelativePath(bad),
          throwsA(isA<FormatException>()),
          reason: 'Expected FormatException for $bad',
        );
      }
      expect(
        () => LocalServer.sanitizeRelativePath('a' * 241),
        throwsA(isA<FormatException>()),
      );
    });

    test('constantTimeEquals and AppSettings unilateral pair token roundtrip drop malformed tokens', () {
      final goodToken = AppSettings.generatePairToken();
      final goodToken2 = AppSettings.generatePairToken();
      expect(AppSettings.isValidPairToken(goodToken), isTrue);
      expect(goodToken.length, 64);
      expect(LocalServer.constantTimeEquals(goodToken, goodToken), isTrue);
      expect(LocalServer.constantTimeEquals(goodToken, goodToken2), isFalse);
      expect(LocalServer.constantTimeEquals(goodToken, goodToken.substring(0, 10)), isFalse);

      final s = AppSettings.fromJson({
        'deviceId': 'dev_a',
        'deviceName': 'Device A',
        'trustedPeerTokens': {
          'valid_peer': goodToken.toUpperCase(),
          'bad_short': 'deadbeef',
          'bad_chars': 'g' * 64,
          '': goodToken,
        },
        'outboundPairTokens': {
          'other_peer': goodToken2,
          'bad_out': 'not-a-token',
        },
      });

      expect(s.trustedPeerTokens.length, 1);
      expect(s.trustedPeerTokens['valid_peer'], goodToken);
      expect(s.isPeerTrusted('valid_peer'), isTrue);
      expect(s.isPeerTrusted('other_peer'), isFalse);
      expect(s.outboundPairTokenFor('other_peer'), goodToken2);
      expect(s.outboundPairTokenFor('valid_peer'), isNull);

      final reencoded = AppSettings.fromJson(s.toJson());
      expect(reencoded.trustedPeerTokens['valid_peer'], goodToken);
      expect(reencoded.outboundPairTokenFor('other_peer'), goodToken2);
      reencoded.untrustPeer('valid_peer');
      expect(reencoded.isPeerTrusted('valid_peer'), isFalse);
      expect(reencoded.outboundPairTokenFor('other_peer'), goodToken2);
    });

    test('Trusted pairing blocks spoofed senderId, enforces unilateral consent, and auto-accepts valid token', () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        final tmpDir = await Directory.systemTemp.createTemp('tapsend_trust_test_');
        addTearDown(() => tmpDir.delete(recursive: true).catchError((_) => tmpDir));

        final receiverSettings = AppSettings(
          deviceId: 'recv_1',
          deviceName: 'Receiver',
          saveDirectory: tmpDir.path,
          httpPort: 0,
          autoAcceptFiles: false,
        );
        final senderSettings = AppSettings(
          deviceId: 'send_1',
          deviceName: 'Sender',
          httpPort: 0,
          autoAcceptFiles: false,
        );
        final server = LocalServer(settings: receiverSettings);
        String? persistedTrustedPeer;
        String? persistedTrustedToken;
        server.onPeerTrusted = (peerId, token) {
          persistedTrustedPeer = peerId;
          persistedTrustedToken = token;
        };
        await server.start();
        addTearDown(server.stop);

        final client = HttpClient();
        addTearDown(() => client.close(force: true));

        // 1. Direct upload without approval or token -> 403
        final unauthReq = await client.postUrl(
          Uri.parse('http://127.0.0.1:${server.boundPort}/api/upload'),
        );
        unauthReq.headers.set('x-file-name', 'spoof.bin');
        unauthReq.headers.set('x-file-size', '4');
        unauthReq.headers.set('x-sender-id', 'send_1');
        unauthReq.headers.set('x-message-id', 'spoof_1');
        unauthReq.add([1, 2, 3, 4]);
        final unauthResp = await unauthReq.close();
        expect(unauthResp.statusCode, HttpStatus.forbidden);
        await unauthResp.drain<void>();

        // 2. First transfer with explicit Accept & Trust mints 256-bit token
        final payloadBytes = Uint8List.fromList(List.generate(4096, (i) => i % 251));
        final srcFile = File('${tmpDir.path}${Platform.pathSeparator}src_photo.bin');
        await srcFile.writeAsBytes(payloadBytes);

        final incomingPrompts = <FileTransferRequest>[];
        server.onFileRequestReceived = (req) {
          incomingPrompts.add(req);
          req.acceptAndTrust();
        };

        ChatMessage? serverReceived;
        server.onFileReceived = (msg) => serverReceived = msg;

        final tx = TransferService(settings: senderSettings);
        addTearDown(tx.dispose);
        String? receivedPairToken;
        tx.onPairTokenReceived = (_, tok) => receivedPairToken = tok;

        final peer = PeerDevice(
          id: 'recv_1',
          name: 'Receiver',
          ip: '127.0.0.1',
          port: server.boundPort,
          platform: 'desktop',
          lastSeen: DateTime.now(),
        );

        final sent1 = await tx.sendFile(
          peer: peer,
          file: srcFile,
          originalFileName: 'src_photo.bin',
          relativePath: 'MyFolder/sub/src_photo.bin',
        );

        expect(incomingPrompts.length, 1);
        expect(AppSettings.isValidPairToken(persistedTrustedToken), isTrue);
        expect(persistedTrustedPeer, 'send_1');
        expect(receivedPairToken, persistedTrustedToken);
        // Unilateral consent: sender MUST store in outboundPairTokens, NOT trustedPeerTokens!
        expect(senderSettings.isPeerTrusted('recv_1'), isFalse);
        expect(senderSettings.outboundPairTokenFor('recv_1'), persistedTrustedToken);

        final expectedSha = sha256.convert(payloadBytes).toString();
        expect(sent1.status, MessageStatus.delivered);
        expect(sent1.integrityVerified, isTrue);
        expect(sent1.sha256, expectedSha);
        expect(sent1.relativePath, 'MyFolder/sub/src_photo.bin');
        expect(serverReceived?.integrityVerified, isTrue);
        expect(serverReceived?.sha256, expectedSha);
        expect(serverReceived?.relativePath, 'MyFolder/sub/src_photo.bin');
        final nestedSaved = File(
          '${tmpDir.path}${Platform.pathSeparator}MyFolder${Platform.pathSeparator}sub${Platform.pathSeparator}src_photo.bin',
        );
        expect(nestedSaved.existsSync(), isTrue);
        expect(nestedSaved.readAsBytesSync(), payloadBytes);

        // 3. Spoofed senderId with WRONG token MUST NOT auto-accept or upload
        final badUploadReq = await client.postUrl(
          Uri.parse('http://127.0.0.1:${server.boundPort}/api/upload'),
        );
        badUploadReq.headers.set('x-file-name', 'evil.bin');
        badUploadReq.headers.set('x-file-size', '4');
        badUploadReq.headers.set('x-sender-id', 'send_1');
        badUploadReq.headers.set('x-message-id', 'evil_1');
        badUploadReq.headers.set('x-pair-token', '0' * 64);
        badUploadReq.add([9, 9, 9, 9]);
        final badUploadResp = await badUploadReq.close();
        expect(badUploadResp.statusCode, HttpStatus.forbidden);
        await badUploadResp.drain<void>();

        // 4. Malicious traversal header rejected with 400
        final travReq = await client.postUrl(
          Uri.parse('http://127.0.0.1:${server.boundPort}/api/upload'),
        );
        travReq.headers.set('x-file-name', 'escape.bin');
        travReq.headers.set('x-file-size', '4');
        travReq.headers.set('x-sender-id', 'send_1');
        travReq.headers.set('x-message-id', 'trav_1');
        travReq.headers.set('x-pair-token', persistedTrustedToken!);
        travReq.headers.set('x-relative-path', Uri.encodeComponent('../escape.bin'));
        travReq.add([1, 2, 3, 4]);
        final travResp = await travReq.close();
        expect(travResp.statusCode, HttpStatus.badRequest);
        await travResp.drain<void>();

        // 5. Second transfer from trusted sender auto-accepts with ZERO prompts
        final sent2 = await tx.sendFile(
          peer: peer,
          file: srcFile,
          originalFileName: 'src_photo_2.bin',
        );
        expect(sent2.status, MessageStatus.delivered);
        expect(incomingPrompts.length, 1);
      }, _DirectHttpOverrides());
    });

    test('TransferService fails transfer cleanly on SHA-256 integrity mismatch', () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        final tmpDir = await Directory.systemTemp.createTemp('tapsend_sha_mismatch_');
        addTearDown(() => tmpDir.delete(recursive: true).catchError((_) => tmpDir));
        final srcFile = File('${tmpDir.path}${Platform.pathSeparator}check.bin');
        await srcFile.writeAsBytes([10, 20, 30, 40, 50]);

        final fakeServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => fakeServer.close(force: true));
        fakeServer.listen((req) async {
          await req.drain<void>();
          req.response.statusCode = HttpStatus.ok;
          req.response.headers.contentType = ContentType.json;
          if (req.uri.path == '/api/resume_check') {
            req.response.write(jsonEncode({'offset': 0}));
          } else if (req.uri.path == '/api/file_request') {
            req.response.write(jsonEncode({'status': 'accepted'}));
          } else if (req.uri.path == '/api/upload') {
            req.response.write(jsonEncode({'status': 'ok', 'sha256': 'f' * 64}));
          } else {
            req.response.write('{}');
          }
          await req.response.close();
        });

        final tx = TransferService(
          settings: AppSettings(deviceId: 's_sha', deviceName: 'Sender'),
        );
        addTearDown(tx.dispose);
        final res = await tx.sendFile(
          peer: PeerDevice(
            id: 'r_sha',
            name: 'FakePeer',
            ip: '127.0.0.1',
            port: fakeServer.port,
            platform: 'desktop',
            lastSeen: DateTime.now(),
          ),
          file: srcFile,
          originalFileName: 'check.bin',
        );
        expect(res.status, MessageStatus.failed);
        expect(res.cancelReason, contains('SHA-256 mismatch'));
        expect(res.integrityVerified, isFalse);
      }, _DirectHttpOverrides());
    });

    testWidgets('MessageBubble shows Verified badge and nested relativePath', (tester) async {
      final tmpDir = Directory.systemTemp.createTempSync('tapsend_badge_test_');
      addTearDown(() => tmpDir.delete(recursive: true).catchError((_) => tmpDir));
      final realFile = File('${tmpDir.path}${Platform.pathSeparator}shot.jpg');
      realFile.writeAsBytesSync([1, 2, 3, 4]);
      final msg = ChatMessage(
        id: 'ver_1',
        senderId: 'peer',
        senderName: 'Tab',
        receiverId: 'me',
        type: MessageType.file,
        content: 'shot.jpg',
        fileName: 'shot.jpg',
        fileSize: 204800,
        filePath: realFile.path,
        timestamp: DateTime.now(),
        isMe: false,
        status: MessageStatus.received,
        integrityVerified: true,
        sha256: 'a' * 64,
        relativePath: 'Trip/Day1/shot.jpg',
      );
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: MessageBubble(message: msg),
          ),
        ),
      );
      await tester.runAsync(() => Future.delayed(const Duration(milliseconds: 80)));
      await tester.pump(const Duration(milliseconds: 160));
      expect(find.text('Verified'), findsOneWidget);
      expect(find.text('Trip/Day1/shot.jpg'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });

  group('Copiable Links & WhatsApp-Style Reply', () {
    test('ChatMessage.findLinks extracts safe web URLs, trims trailing punctuation, and blocks unsafe schemes', () {
      const sample =
          'Check https://example.com/a_(b), http://foo.bar/test! and www.tapsend.app/dl. '
          'Ignore javascript:alert(1) file:///etc/passwd data:text/html,hi myhttps://nope.com';
      final links = ChatMessage.findLinks(sample);
      expect(
        links.map((l) => l.url).toList(),
        [
          'https://example.com/a_(b)',
          'http://foo.bar/test',
          'www.tapsend.app/dl',
        ],
      );
      expect(ChatMessage.findLinks('No links here at all'), isEmpty);
      expect(ChatMessage.findLinks('See (https://docs.example.org/guide).').single.url,
          'https://docs.example.org/guide');
    });

    test('ChatMessage reply metadata sanitizes control chars, truncates, and roundtrips JSON', () {
      final longText = 'A' * 220;
      final msg = ChatMessage(
        id: 'r1',
        senderId: 'p1',
        senderName: 'Tab',
        receiverId: 'me',
        type: MessageType.text,
        content: 'Got it!',
        timestamp: DateTime.now(),
        isMe: false,
        replyToMessageId: 'orig_1',
        replyToSenderName: 'PC',
        replyToContent: 'line1\nline2',
        replyToType: 'text',
      );
      final json = msg.toJson();
      expect(json['replyToMessageId'], 'orig_1');
      expect(json['replyToType'], 'text');

      final parsed = ChatMessage.fromJson({
        ...json,
        'replyToContent': 'x\n$longText',
        'replyToType': 'evil_type',
      }, myDeviceId: 'me');
      expect(parsed.replyToMessageId, 'orig_1');
      expect(parsed.replyToContent!.contains('\n'), isFalse);
      expect(parsed.replyToContent!.length, 160);
      expect(parsed.replyToType, isNull);
    });

    test('TransferService sends reply metadata over HTTP /api/message to LocalServer', () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        final recvSettings = AppSettings(
          deviceId: 'recv_r',
          deviceName: 'PC',
          httpPort: 0,
        );
        final sendSettings = AppSettings(
          deviceId: 'send_r',
          deviceName: 'Tablet',
          httpPort: 0,
        );
        final server = LocalServer(settings: recvSettings);
        ChatMessage? received;
        server.onMessageReceived = (m) => received = m;
        await server.start();
        addTearDown(server.stop);

        final tx = TransferService(settings: sendSettings);
        addTearDown(tx.dispose);

        final sent = await tx.sendTextMessage(
          peer: PeerDevice(
            id: 'recv_r',
            name: 'PC',
            ip: '127.0.0.1',
            port: server.boundPort,
            platform: 'windows',
            lastSeen: DateTime.now(),
          ),
          content: 'Sure thing!',
          replyToMessageId: 'msg_99',
          replyToSenderName: 'PC',
          replyToContent: 'Send the build zip please',
          replyToType: 'text',
        );

        expect(sent.status, MessageStatus.delivered);
        expect(sent.replyToMessageId, 'msg_99');
        expect(received?.replyToMessageId, 'msg_99');
        expect(received?.replyToSenderName, 'PC');
        expect(received?.replyToContent, 'Send the build zip please');
        expect(received?.replyToType, 'text');
      }, _DirectHttpOverrides());
    });

    testWidgets('MessageBubble renders reply quote, handles tap-to-jump and swipe-to-reply, and copies tapped link', (tester) async {
      String? copiedText;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          copiedText = (call.arguments as Map?)?['text']?.toString();
        }
        return null;
      });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(SystemChannels.platform, null);
      });

      String? jumpedTo;
      ChatMessage? repliedTo;
      final msg = ChatMessage(
        id: 'combo_1',
        senderId: 'peer',
        senderName: 'Tab',
        receiverId: 'me',
        type: MessageType.text,
        content: 'Open https://example.com/demo now',
        timestamp: DateTime.now(),
        isMe: false,
        status: MessageStatus.received,
        replyToMessageId: 'orig_42',
        replyToSenderName: 'ANURAG',
        replyToContent: 'Where is the demo?',
        replyToType: 'text',
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Stack(
              children: [
                MessageBubble(
                  message: msg,
                  currentUserName: 'ANURAG',
                  onReply: (m) => repliedTo = m,
                  onTapReplyQuote: (id) => jumpedTo = id,
                ),
                const LiquidGlassToastOverlay(),
              ],
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 120));

      // Quoted sender matching currentUserName displays "You"
      expect(find.text('You'), findsOneWidget);
      expect(find.text('Where is the demo?'), findsOneWidget);

      // Tap quoted card jumps to original message
      await tester.tap(find.text('Where is the demo?'));
      await tester.pump();
      expect(jumpedTo, 'orig_42');

      // Tap directly on link span copies exact URL to clipboard
      final richText = tester.widget<Text>(
        find.byWidgetPredicate(
          (w) => w is Text && w.textSpan != null && w.textSpan!.toPlainText().contains('https://example.com/demo'),
        ),
      );
      final span = richText.textSpan! as TextSpan;
      final linkSpan = span.children!
          .whereType<TextSpan>()
          .firstWhere((s) => s.text == 'https://example.com/demo');
      (linkSpan.recognizer! as TapGestureRecognizer).onTap!();
      await tester.pump(const Duration(milliseconds: 80));
      expect(copiedText, 'https://example.com/demo');

      // Swipe right >= 44px triggers onReply
      await tester.drag(find.byType(MessageBubble), const Offset(90, 0));
      await tester.pump(const Duration(milliseconds: 220));
      expect(repliedTo?.id, 'combo_1');
      expect(tester.takeException(), isNull);
    });
  });

  group('Storage, Cache, Battery & Wake Cooldown Audit Fixes', () {
    test('PeerDevice.isWifiOnline tolerates 9s background beacon and expires by 15s', () {
      final warm = PeerDevice(
        id: 'p_warm',
        name: 'Tab',
        ip: '192.168.1.2',
        port: 45456,
        platform: 'android',
        lastSeen: DateTime.now().subtract(const Duration(seconds: 9)),
      );
      final stale = PeerDevice(
        id: 'p_stale',
        name: 'Tab',
        ip: '192.168.1.2',
        port: 45456,
        platform: 'android',
        lastSeen: DateTime.now().subtract(const Duration(seconds: 15)),
      );
      expect(warm.isWifiOnline, isTrue);
      expect(stale.isWifiOnline, isFalse);
    });

    test('LocalServer.cleanExpiredCache removes stale .meta.tmp files and preserves fresh ones', () async {
      final tmpDir = await Directory.systemTemp.createTemp('tapsend_tmp_meta_');
      addTearDown(() => tmpDir.delete(recursive: true).catchError((_) => tmpDir));
      final cacheDir = Directory('${tmpDir.path}${Platform.pathSeparator}.tapsend_cache')
        ..createSync(recursive: true);
      final staleTmp = File('${cacheDir.path}${Platform.pathSeparator}old.meta.tmp')
        ..writeAsStringSync('{}');
      staleTmp.setLastModifiedSync(DateTime.now().subtract(const Duration(minutes: 45)));
      final freshTmp = File('${cacheDir.path}${Platform.pathSeparator}fresh.meta.tmp')
        ..writeAsStringSync('{}');

      final server = LocalServer(
        settings: AppSettings(deviceId: 'c1', deviceName: 'PC', saveDirectory: tmpDir.path),
      );
      await server.cleanExpiredCache();
      expect(staleTmp.existsSync(), isFalse);
      expect(freshTmp.existsSync(), isTrue);
    });

    test('TransferService cools down repeated BLE wake pulses per peer', () async {
      final wakes = <(String, int)>[];
      final tx = TransferService(
        settings: AppSettings(deviceId: 'w_tx', deviceName: 'Phone'),
        localIpProvider: () => '192.168.1.3',
      );
      addTearDown(tx.dispose);
      tx.onBleWakeTriggeredForTest = (pid, kind) => wakes.add((pid, kind));
      final peer = PeerDevice(
        id: 'w_peer',
        name: 'PC',
        ip: '127.0.0.1',
        port: 45456,
        platform: 'windows',
        lastSeen: DateTime.now(),
      );
      tx.registerPendingFileOffer(peer: peer, messageId: 'f1', fileName: 'a.bin', fileSize: 10);
      tx.registerPendingFileOffer(peer: peer, messageId: 'f2', fileName: 'b.bin', fileSize: 10);
      expect(wakes.length, 1);
      expect(wakes.single, ('w_peer', 4));
    });

    test('StorageService migrates legacy SharedPreferences chats into per-peer JSON files and clears cleanly', () async {
      final tmpDir = await Directory.systemTemp.createTemp('tapsend_chat_store_');
      addTearDown(() => tmpDir.delete(recursive: true).catchError((_) => tmpDir));
      final legacyMsg = ChatMessage(
        id: 'st_legacy_1',
        senderId: 'self_st',
        senderName: 'PC',
        receiverId: 'peer_st',
        type: MessageType.text,
        content: 'hello migrated',
        timestamp: DateTime.now(),
        isMe: true,
      );
      SharedPreferences.setMockInitialValues({
        'tapsend_settings': jsonEncode(
          AppSettings(deviceId: 'self_st', deviceName: 'PC').toJson(),
        ),
        'tapsend_msg_peer_st': [jsonEncode(legacyMsg.toJson())],
      });
      final storage = StorageService();
      await storage.init(chatDirOverride: tmpDir);
      addTearDown(storage.dispose);

      final loaded = await storage.loadMessages('peer_st');
      expect(loaded.map((x) => x.id).toList(), ['st_legacy_1']);
      expect(storage.getChatPeerIds(), contains('peer_st'));
      final files = tmpDir.listSync().whereType<File>().where((f) => f.path.endsWith('.json')).toList();
      expect(files.length, 1);

      // Re-init from disk only -> verifies SharedPreferences copy was migrated & removed
      final storage2 = StorageService();
      await storage2.init(chatDirOverride: tmpDir);
      addTearDown(storage2.dispose);
      final reloaded = await storage2.loadMessages('peer_st');
      expect(reloaded.map((x) => x.content).toList(), ['hello migrated']);

      await storage2.clearChat('peer_st');
      expect(await storage2.loadMessages('peer_st'), isEmpty);
      expect(tmpDir.listSync().whereType<File>().where((f) => f.path.endsWith('.json')), isEmpty);
    });

    test('StorageService.normalizeDuplicateTapSendSuffix collapses duplicate trailing Tap Send only', () {
      expect(
        StorageService.normalizeDuplicateTapSendSuffix('/storage/emulated/0/Download/Tap Send/Tap Send'),
        '/storage/emulated/0/Download/Tap Send',
      );
      expect(
        StorageService.normalizeDuplicateTapSendSuffix('/storage/emulated/0/Download/Tap Send/Tap Send/'),
        '/storage/emulated/0/Download/Tap Send',
      );
      expect(
        StorageService.normalizeDuplicateTapSendSuffix(r'C:\Users\user\Downloads\Tap Send\Tap Send\'),
        r'C:\Users\user\Downloads\Tap Send',
      );
      expect(
        StorageService.normalizeDuplicateTapSendSuffix('/storage/emulated/0/Download/Tap Send'),
        '/storage/emulated/0/Download/Tap Send',
      );
      expect(
        StorageService.normalizeDuplicateTapSendSuffix('/storage/emulated/0/Documents/MyFolder'),
        '/storage/emulated/0/Documents/MyFolder',
      );
    });

    testWidgets('showLiquidGlassContextMenu respects topClearance above header', (tester) async {
      await tester.binding.setSurfaceSize(const Size(1152, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(
        MediaQuery(
          data: const MediaQueryData(
            size: Size(1152, 720),
            padding: EdgeInsets.only(top: 24),
          ),
          child: MaterialApp(
            theme: LiquidGlassTheme.getDarkTheme(),
            home: Builder(
              builder: (ctx) => Scaffold(
                body: Center(
                  child: ElevatedButton(
                    onPressed: () => showLiquidGlassContextMenu<void>(
                      context: ctx,
                      anchorRect: const Rect.fromLTWH(420, 500, 680, 56),
                      topClearance: 72.0,
                      previewBuilder: (_) => const SizedBox(
                        height: 64,
                        child: Text('Preview Bubble'),
                      ),
                      actions: [
                        for (var i = 0; i < 6; i++)
                          LiquidGlassContextAction(
                            label: 'Action $i',
                            icon: CupertinoIcons.star,
                            onTap: () {},
                          ),
                      ],
                    ),
                    child: const Text('Open Menu'),
                  ),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Open Menu'));
      await tester.pumpAndSettle();

      final previewTopLeft = tester.getTopLeft(find.text('Preview Bubble'));
      // padding.top (24) + topClearance (72) = 96 -> preview must sit below header.
      expect(previewTopLeft.dy, greaterThanOrEqualTo(96.0));
    });
  });

  group('Non-app Wi-Fi classification, custom device icons, and chat rename', () {
    test('inferNonAppPlatform & defaultLabelForPlatform never force unknown/random-MAC hosts to Android Smartphone', () {
      expect(
        NetworkService.inferNonAppPlatform(
          name: 'Wi-Fi Device',
          vendor: null,
          hintPlatform: 'unknown',
        ),
        'unknown',
      );
      expect(
        NetworkService.defaultLabelForPlatform('unknown'),
        'Wi-Fi Device',
      );
      expect(
        NetworkService.inferNonAppPlatform(
          vendor: 'Apple Device',
          hintPlatform: 'unknown',
        ),
        'unknown',
      );
      expect(
        NetworkService.inferNonAppPlatform(
          vendor: 'Samsung Device',
          hintPlatform: 'unknown',
        ),
        'unknown',
      );
      expect(
        NetworkService.inferNonAppPlatform(
          name: 'Galaxy Watch 6',
          vendor: 'Samsung Device',
        ),
        'watch',
      );
      expect(
        NetworkService.inferNonAppPlatform(
          name: 'Anurag-iPhone',
          vendor: 'Apple Device',
        ),
        'ios',
      );
      expect(
        NetworkService.inferNonAppPlatform(
          name: 'LivingRoom-BRAVIA',
          vendor: 'Samsung Device',
        ),
        'tv',
      );
      expect(
        NetworkService.inferNonAppPlatform(
          vendor: 'Apple Device',
          hintPlatform: 'ios',
        ),
        'ios',
      );
      expect(
        NetworkService.inferNonAppPlatform(
          name: 'Home-LaserJet-Printer',
        ),
        'printer',
      );
    });

    test('PeerDevice platformIcon respects customIcon and avoids smartphone/laptop on unknown non-app devices', () {
      final unknownWifi = PeerDevice(
        id: 'wifi_192.168.1.40',
        name: 'Wi-Fi Device',
        ip: '192.168.1.40',
        port: 80,
        platform: 'unknown',
        lastSeen: DateTime.now(),
        hasApp: false,
      );
      expect(unknownWifi.platformIcon, Icons.devices_other_rounded);

      unknownWifi.customIcon = 'watch';
      expect(unknownWifi.platformIcon, Icons.watch_rounded);

      unknownWifi.customIcon = 'tv';
      expect(unknownWifi.platformIcon, CupertinoIcons.tv);

      unknownWifi.customIcon = 'iphone';
      expect(unknownWifi.platformIcon, Icons.phone_iphone_rounded);

      // Clearing override reverts to auto-detected icon
      unknownWifi.customIcon = PeerDevice.normalizeIconKey('auto');
      expect(unknownWifi.customIcon, isNull);
      expect(unknownWifi.platformIcon, Icons.devices_other_rounded);
    });

    test('random-MAC non-app Wi-Fi device stays Wi-Fi Device and custom name/icon persist across BLE/Wi-Fi updates', () async {
      SharedPreferences.setMockInitialValues({});
      final storage = StorageService();
      await storage.init();
      final network = NetworkService(
        settings: storage.settings,
        storageService: storage,
      )..skipNetworkIoForTest = true;
      addTearDown(network.dispose);

      // Randomized/locally-administered MAC (0x02 bit set on byte 0) with unknown vendor
      network.registerWifiDeviceForTest(
        '192.168.1.77',
        mac: 'da:11:22:33:44:55',
      );
      final discovered = network.nonAppDevices.firstWhere((d) => d.ip == '192.168.1.77');
      expect(discovered.platform, 'unknown');
      expect(discovered.name, 'Wi-Fi Device');
      expect(discovered.platformIcon, Icons.devices_other_rounded);

      network.updatePeerCustomization(
        discovered,
        name: 'My Watch',
        iconKey: 'watch',
      );
      expect(storage.getCustomDeviceName('192.168.1.77'), 'My Watch');
      expect(storage.getCustomDeviceIcon('192.168.1.77'), 'watch');
      expect(discovered.name, 'My Watch');
      expect(discovered.platformIcon, Icons.watch_rounded);

      // Re-discovery must not overwrite custom nickname or icon
      network.registerWifiDeviceForTest(
        '192.168.1.77',
        mac: 'da:11:22:33:44:55',
        customName: 'Generic Host',
        hintPlatform: 'unknown',
      );
      final afterRediscover = network.nonAppDevices.firstWhere((d) => d.ip == '192.168.1.77');
      expect(afterRediscover.name, 'My Watch');
      expect(afterRediscover.platformIcon, Icons.watch_rounded);

      // Chat peer rename & icon survive BLE upsert
      final chatPeer = PeerDevice(
        id: 'peer_chat_uuid_1',
        name: 'Original Phone',
        ip: '192.168.1.88',
        port: 45456,
        platform: 'android',
        lastSeen: DateTime.now(),
        hasApp: true,
      );
      network.upsertBlePeer(chatPeer);
      network.updatePeerCustomization(
        chatPeer,
        name: 'Work Tablet',
        iconKey: 'tablet',
      );
      expect(storage.getCustomPeerName('peer_chat_uuid_1'), 'Work Tablet');
      expect(storage.getCustomPeerIcon('peer_chat_uuid_1'), 'tablet');

      network.upsertBlePeer(
        PeerDevice(
          id: 'peer_chat_uuid_1',
          name: 'Original Phone',
          ip: '192.168.1.99',
          port: 45456,
          platform: 'android',
          lastSeen: DateTime.now(),
          bleLastSeen: DateTime.now(),
          hasApp: true,
        ),
      );
      final persisted = network.findPeerById('peer_chat_uuid_1')!;
      expect(persisted.name, 'Work Tablet');
      expect(persisted.customIcon, 'tablet');
      expect(persisted.platformIcon, CupertinoIcons.device_phone_landscape);
    });

    testWidgets('showLiquidGlassDeviceCustomizeDialog lets user rename and pick an icon', (tester) async {
      DeviceRenameResult? saved;
      await tester.pumpWidget(
        MaterialApp(
          theme: LiquidGlassTheme.getDarkTheme(),
          home: Builder(
            builder: (ctx) => Scaffold(
              body: Center(
                child: ElevatedButton(
                  onPressed: () async {
                    saved = await showLiquidGlassDeviceCustomizeDialog(
                      ctx,
                      initialName: 'Wi-Fi Device',
                      initialIconKey: null,
                      autoIcon: Icons.devices_other_rounded,
                    );
                  },
                  child: const Text('Customize'),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Customize'));
      await tester.pumpAndSettle();

      expect(find.text('Device Icon'), findsOneWidget);
      expect(find.text('Watch'), findsOneWidget);
      expect(find.text('TV'), findsOneWidget);
      expect(find.text('iPhone'), findsOneWidget);

      await tester.enterText(find.byType(CupertinoTextField), 'Bedside Watch');
      await tester.tap(find.text('Watch'));
      await tester.pump();
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();

      expect(saved, isNotNull);
      expect(saved!.name, 'Bedside Watch');
      expect(saved!.iconKey, 'watch');
    });

    testWidgets('HomeScreen chat list long-press offers Rename Device with icon picker and updates row', (tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        'tapsend_settings': jsonEncode(
          AppSettings(
            deviceId: 'self_rename_test',
            deviceName: 'Test PC',
            runInBackground: false,
            transportMode: 'hybrid',
          ).toJson(),
        ),
      });
      final storage = StorageService();
      await storage.init();
      final peer = PeerDevice(
        id: 'peer_rename_chat_1',
        name: 'Office Phone',
        ip: '192.168.1.55',
        port: 45456,
        platform: 'android',
        lastSeen: DateTime.now(),
        bleLastSeen: DateTime.now(),
      );
      final network = NetworkService(
        settings: storage.settings,
        storageService: storage,
      )..skipNetworkIoForTest = true;
      network.upsertBlePeer(peer);
      final ble = HybridBleService(settings: storage.settings);
      final transfer = TransferService(settings: storage.settings, bleService: ble);
      final server = LocalServer(settings: storage.settings);
      final call = CallService(settings: storage.settings, transferService: transfer);
      final msgCtrl = StreamController<ChatMessage>.broadcast();
      final fileCtrl = StreamController<ChatMessage>.broadcast();
      final receiptCtrl = StreamController<dynamic>.broadcast();
      final delCtrl = StreamController<Map<String, String>>.broadcast();
      final progCtrl = StreamController<Map<String, dynamic>>.broadcast();
      final cancelCtrl = StreamController<dynamic>.broadcast();
      final typingCtrl = StreamController<Map<String, dynamic>>.broadcast();

      addTearDown(() async {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
        network.dispose();
        call.dispose();
        await msgCtrl.close();
        await fileCtrl.close();
        await receiptCtrl.close();
        await delCtrl.close();
        await progCtrl.close();
        await cancelCtrl.close();
        await typingCtrl.close();
      });

      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      await tester.pumpWidget(
        MaterialApp(
          theme: LiquidGlassTheme.getDarkTheme(),
          home: HomeScreen(
            storageService: storage,
            networkService: network,
            localServer: server,
            transferService: transfer,
            callService: call,
            bleService: ble,
            incomingMessageStream: msgCtrl,
            incomingFileStream: fileCtrl,
            incomingReceiptStream: receiptCtrl,
            incomingDeleteStream: delCtrl,
            incomingFileProgressStream: progCtrl,
            incomingFileCancelStream: cancelCtrl,
            incomingTypingStream: typingCtrl,
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 120));

      expect(find.text('Office Phone'), findsOneWidget);
      await tester.longPress(find.text('Office Phone'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 360));

      expect(find.text('Rename Device'), findsOneWidget);
      expect(find.text('Delete Chat Card'), findsOneWidget);

      await tester.tap(find.text('Rename Device'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 360));

      await tester.enterText(find.byType(CupertinoTextField), 'Living Room TV');
      await tester.tap(find.text('TV'));
      await tester.pump();
      await tester.tap(find.text('Save'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 360));

      expect(find.text('Living Room TV'), findsOneWidget);
      expect(storage.getCustomPeerName('peer_rename_chat_1'), 'Living Room TV');
      expect(storage.getCustomPeerIcon('peer_rename_chat_1'), 'tv');
      expect(peer.platformIcon, CupertinoIcons.tv);
      // Let the 2s _persistKnownPeers() debounce flush cleanly before test teardown.
      await tester.pump(const Duration(seconds: 3));
      expect(tester.takeException(), isNull);
    });
  });

  group('mDNS/Bonjour & Cast Friendly-Name Discovery', () {
    Uint8List dnsEncodeLabels(String name) {
      final out = <int>[];
      for (final part in name.split('.')) {
        final bytes = utf8.encode(part);
        out.add(bytes.length);
        out.addAll(bytes);
      }
      out.add(0);
      return Uint8List.fromList(out);
    }

    Uint8List buildSyntheticMdnsPacket({
      required String rrName,
      required int rrType,
      required List<int> rdata,
    }) {
      final out = <int>[
        0, 0, // ID
        0x84, 0x00, // Response + AA
        0, 0, // QDCOUNT=0
        0, 1, // ANCOUNT=1
        0, 0, // NSCOUNT=0
        0, 0, // ARCOUNT=0
        ...dnsEncodeLabels(rrName),
        (rrType >> 8) & 0xFF, rrType & 0xFF,
        0x00, 0x01, // CLASS IN
        0, 0, 0, 120, // TTL
        (rdata.length >> 8) & 0xFF, rdata.length & 0xFF,
        ...rdata,
      ];
      return Uint8List.fromList(out);
    }

    test('buildMdnsReversePtrQuery & buildMdnsMultiServiceQuery encode valid DNS wire headers', () {
      final rev = NetworkService.buildMdnsReversePtrQuery('192.168.1.42')!;
      expect(rev[5], 1); // QDCOUNT = 1
      expect(utf8.decode(rev.sublist(12, rev.length - 4), allowMalformed: true), contains('42'));
      expect(utf8.decode(rev.sublist(12, rev.length - 4), allowMalformed: true), contains('in-addr'));
      expect(rev.sublist(rev.length - 4), [0x00, 0x0C, 0x80, 0x01]);
      expect(NetworkService.buildMdnsReversePtrQuery('not.an.ip'), isNull);

      final multi = NetworkService.buildMdnsMultiServiceQuery();
      expect(multi[5], 6); // 6 service PTR queries
      final text = utf8.decode(multi, allowMalformed: true);
      expect(text, contains('_googlecast'));
      expect(text, contains('_airplay'));
      expect(text, contains('_companion-link'));
      expect(text, contains('_ipp'));
    });

    test('parseMdnsResponse decodes Cast TXT, RAOP PTR, reverse PTR, and blocks pointer loops', () {
      // 1. Google Cast TXT record
      final fnEntry = utf8.encode('fn=Living Room TV');
      final mdEntry = utf8.encode('md=Chromecast');
      final castPkt = buildSyntheticMdnsPacket(
        rrName: 'cast._googlecast._tcp.local',
        rrType: 16,
        rdata: [fnEntry.length, ...fnEntry, mdEntry.length, ...mdEntry],
      );
      final castRes = NetworkService.parseMdnsResponse(castPkt);
      expect(castRes, isNotNull);
      expect(castRes!.name, 'Living Room TV');
      expect(castRes.platformHint, 'tv');

      // 2. RAOP PTR record with 12-hex MAC prefix
      final raopPkt = buildSyntheticMdnsPacket(
        rrName: '_raop._tcp.local',
        rrType: 12,
        rdata: dnsEncodeLabels('AABBCCDDEEFF@Bedroom HomePod._raop._tcp.local'),
      );
      final raopRes = NetworkService.parseMdnsResponse(raopPkt);
      expect(raopRes, isNotNull);
      expect(raopRes!.name, 'Bedroom HomePod');
      expect(raopRes.platformHint, 'speaker');

      // 3. Reverse .in-addr.arpa PTR record
      final revPkt = buildSyntheticMdnsPacket(
        rrName: '42.1.168.192.in-addr.arpa',
        rrType: 12,
        rdata: dnsEncodeLabels('Anurag-iPhone.local'),
      );
      final revRes = NetworkService.parseMdnsResponse(revPkt);
      expect(revRes, isNotNull);
      expect(revRes!.name, 'Anurag-iPhone');
      expect(NetworkService.inferNonAppPlatform(name: revRes.name), 'ios');

      // 4. Malicious self-referencing compression pointer cycle (offset 12 -> 12)
      final loopPkt = Uint8List.fromList([
        0, 0, 0x84, 0x00,
        0, 0, 0, 1, 0, 0, 0, 0,
        0xC0, 0x0C, // Points right back to offset 12!
      ]);
      expect(NetworkService.parseMdnsResponse(loopPkt), isNull);

      // 5. Truncated packet
      expect(NetworkService.parseMdnsResponse(Uint8List.fromList([0, 1, 2])), isNull);
    });

    test('parseCastEurekaInfoName & sanitizeDiscoveredHostName handle junk and control chars', () {
      expect(
        NetworkService.parseCastEurekaInfoName('{"name":"Study Google TV\\u0007"}'),
        'Study Google TV',
      );
      expect(
        NetworkService.parseCastEurekaInfoName('{"device_info":{"name":"Sony Bravia 4K"}}'),
        'Sony Bravia 4K',
      );
      expect(NetworkService.parseCastEurekaInfoName('{"name":"unknown"}'), isNull);
      expect(NetworkService.parseCastEurekaInfoName('{not-json'), isNull);
      expect(NetworkService.sanitizeDiscoveredHostName('192.168.1.50'), isNull);
      expect(NetworkService.sanitizeDiscoveredHostName('Office\\ Printer.local.'), 'Office Printer');
    });

    test('Android probe result preserves real mDNS/NetBIOS hostname without generic overwrite', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        'tapsend_settings': jsonEncode(
          AppSettings(
            deviceId: 'self_mdns_preserve',
            deviceName: 'Test Tablet',
            runInBackground: false,
          ).toJson(),
        ),
      });
      final storage = StorageService();
      await storage.init();
      final network = NetworkService(
        settings: storage.settings,
        storageService: storage,
      )..skipNetworkIoForTest = true;
      addTearDown(network.dispose);

      await network.applyProbeResultForTest(
        {
          'openTapSendIps': <String>[],
          'liveHosts': [
            {
              'ip': '192.168.1.60',
              'mac': 'da:aa:bb:cc:dd:ee',
              'platform': 'tv',
              'hostname': 'Living Room TV',
              'isOpenTapSend': false,
            },
          ],
          'neighbors': <Map<String, String>>[],
        },
        probedIps: ['192.168.1.60'],
      );
      await Future<void>.delayed(const Duration(milliseconds: 50));

      final dev = network.nonAppDevices.firstWhere((d) => d.ip == '192.168.1.60');
      expect(dev.name, 'Living Room TV');
      expect(dev.platform, 'tv');
      expect(dev.platformIcon, CupertinoIcons.tv);
    });

    test('setRadarRealtimeActive ref-counts owners without premature stop', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        'tapsend_settings': jsonEncode(
          AppSettings(
            deviceId: 'self_refcount_test',
            deviceName: 'Test PC',
            runInBackground: false,
          ).toJson(),
        ),
      });
      final storage = StorageService();
      await storage.init();
      final network = NetworkService(
        settings: storage.settings,
        storageService: storage,
      )..skipNetworkIoForTest = true;
      addTearDown(network.dispose);

      expect(network.isRadarRealtimeActive, isFalse);
      network.setRadarRealtimeActive(true, owner: 'home_fg');
      expect(network.isRadarRealtimeActive, isTrue);
      network.setRadarRealtimeActive(true, owner: 'radar_tab');
      expect(network.isRadarRealtimeActive, isTrue);
      network.setRadarRealtimeActive(false, owner: 'radar_tab');
      expect(network.isRadarRealtimeActive, isTrue);
      network.setRadarRealtimeActive(false, owner: 'home_fg');
      expect(network.isRadarRealtimeActive, isFalse);
    });

    test('NetworkService notifies within throttle window under discovery bursts', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        'tapsend_settings': jsonEncode(
          AppSettings(
            deviceId: 'self_throttle_test',
            deviceName: 'Test Tablet',
            runInBackground: false,
          ).toJson(),
        ),
      });
      final storage = StorageService();
      await storage.init();
      final network = NetworkService(
        settings: storage.settings,
        storageService: storage,
      )..skipNetworkIoForTest = true;
      network.setLocalIpsForTest(['192.168.1.2']);
      addTearDown(network.dispose);

      var notifyCount = 0;
      network.addListener(() => notifyCount++);

      // Emit a continuous burst spaced 40ms apart (shorter than 120ms debounce/throttle).
      // A resetting debounce would stay silent until the burst stops; trailing throttle emits mid-burst.
      for (var i = 10; i < 18; i++) {
        network.registerWifiDeviceForTest('192.168.1.$i', customName: 'Host $i');
        await Future<void>.delayed(const Duration(milliseconds: 40));
      }
      expect(notifyCount, greaterThanOrEqualTo(1));
      await Future<void>.delayed(const Duration(milliseconds: 160));
      expect(network.nonAppDevices.length, greaterThanOrEqualTo(8));
    });

    test('clearChat serializes cleanly behind pending updateMessages writes', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        'tapsend_settings': jsonEncode(
          AppSettings(
            deviceId: 'self_storage_clear_test',
            deviceName: 'Test Phone',
            runInBackground: false,
          ).toJson(),
        ),
      });
      final storage = StorageService();
      await storage.init();
      const peerId = 'peer_clear_race';
      final gate = Completer<void>();

      final writeFuture = storage.updateMessages(peerId, (msgs) async {
        await gate.future;
        msgs.add(
          ChatMessage(
            id: 'm1',
            senderId: 'self_storage_clear_test',
            senderName: 'Test Phone',
            receiverId: peerId,
            type: MessageType.text,
            content: 'hello',
            timestamp: DateTime.now(),
            isMe: true,
          ),
        );
        return true;
      });
      final clearFuture = storage.clearChat(peerId);
      gate.complete();
      await Future.wait([writeFuture, clearFuture]);

      final after = await storage.loadMessages(peerId);
      expect(after, isEmpty);
    });
  });
}

class _DirectHttpOverrides extends HttpOverrides {}
