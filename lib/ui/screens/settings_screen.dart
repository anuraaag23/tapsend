import 'dart:async';
import 'dart:io';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../../services/call_service.dart';
import '../../services/hybrid_ble_service.dart';
import '../../services/native_audio_service.dart';
import '../../services/network_service.dart';
import '../../services/notification_service.dart';
import '../../services/security_service.dart';
import '../../services/storage_service.dart';
import '../../theme/clay_theme.dart';
import '../../theme/clay_widgets.dart';
import '../../theme/ios_animated_icons.dart';
import '../../theme/liquid_glass_slider.dart';
import '../../theme/liquid_glass_surface.dart';
import '../../theme/liquid_glass_theme.dart';
import '../../theme/liquid_glass_toggle.dart';
import '../../theme/rubber_elastic.dart';
import '../../theme/responsive_layout.dart';
import '../widgets/liquid_glass_info_sheet.dart';
import '../widgets/liquid_glass_toast_overlay.dart';
import 'lock_screen.dart';

class SettingsScreen extends StatefulWidget {
  final StorageService storageService;
  final NetworkService networkService;
  final HybridBleService? bleService;
  final SecurityService? securityService;
  final VoidCallback? onThemeChanged;
  final bool embedInScaffold;

  const SettingsScreen({
    super.key,
    required this.storageService,
    required this.networkService,
    this.bleService,
    this.securityService,
    this.onThemeChanged,
    this.embedInScaffold = true,
  });

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  late TextEditingController _nameController;
  late AnimationController _rotateController;
  bool _isBatteryIgnored = true;
  bool _startMinimizedAtLogin = false;
  Timer? _clarityDebounceTimer;
  late final ValueNotifier<double> _clarityNotifier;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _clarityNotifier = ValueNotifier<double>(
      widget.storageService.settings.glassStrength,
    );
    _nameController = TextEditingController(
      text: widget.storageService.settings.deviceName,
    );
    _rotateController = AnimationController(
      duration: const Duration(milliseconds: 900),
      vsync: this,
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _runAfterRouteSettled(() {
        _refreshBatteryStatus();
        _refreshWindowsStartupStatus();
      });
    });
  }

  void _runAfterRouteSettled(VoidCallback action) {
    final anim = ModalRoute.of(context)?.animation;
    if (anim == null || anim.isCompleted) {
      action();
      return;
    }
    void listener(AnimationStatus status) {
      if (status == AnimationStatus.completed || status == AnimationStatus.dismissed) {
        anim.removeStatusListener(listener);
        if (mounted && status == AnimationStatus.completed) {
          action();
        }
      }
    }
    anim.addStatusListener(listener);
  }

  Future<void> _refreshBatteryStatus() async {
    if (!Platform.isAndroid) return;
    final val = await NativeAudioService.isBatteryOptimizationIgnored();
    if (mounted) setState(() => _isBatteryIgnored = val);
  }

  Future<void> _refreshWindowsStartupStatus() async {
    if (!Platform.isWindows) return;
    final enabled = await NotificationService().isLaunchAtStartupEnabled();
    if (mounted) {
      setState(() => _startMinimizedAtLogin = enabled);
      if (widget.storageService.settings.startMinimizedAtLogin != enabled) {
        widget.storageService.settings.startMinimizedAtLogin = enabled;
        widget.storageService.saveSettings();
      }
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _refreshBatteryStatus();
      _refreshWindowsStartupStatus();
    }
  }

  @override
  void dispose() {
    _clarityDebounceTimer?.cancel();
    _clarityNotifier.dispose();
    WidgetsBinding.instance.removeObserver(this);
    _rotateController.dispose();
    _nameController.dispose();
    super.dispose();
  }

  void _saveDeviceName() {
    final newName = _nameController.text.trim();
    if (newName.isNotEmpty) {
      widget.storageService.settings.deviceName = newName;
      widget.storageService.saveSettings();
      widget.networkService.broadcastNow();
      widget.bleService?.broadcastAnnouncement(localIp: widget.networkService.myLocalIp);
      setState(() {});
      LiquidGlassToastController.instance.showSuccess(
        'Device Name Updated',
        subtitle: 'Now visible as "$newName"',
      );
    }
  }

  void _updateSettings() {
    widget.storageService.saveSettings();
    widget.networkService.broadcastNow();
    setState(() {});
  }

  Future<void> _pickDirectory() async {
    try {
      final result = await FilePicker.getDirectoryPath();
      if (!mounted) return;
      if (result != null) {
        widget.storageService.settings.saveDirectory = result;
        _updateSettings();
      }
    } catch (e) {
      if (mounted) {
        LiquidGlassToastController.instance.showError(
          'Folder Selection Failed',
          subtitle: '$e',
        );
      }
    }
  }

  Future<void> _handleAppLockToggle(bool enable) async {
    final sec = widget.securityService;
    if (sec == null) return;

    if (enable) {
      final pin = await Navigator.push<String>(
        context,
        LiquidGlassPageRoute(
          builder: (_) => LockScreen(securityService: sec, isSettingUpPin: true),
        ),
      );
      if (!mounted) return;

      if (pin != null && pin.length == 6) {
        await sec.setAppLock(
          enabled: true,
          pin: pin,
          biometric: widget.storageService.settings.isBiometricEnabled,
          immediate: widget.storageService.settings.isImmediateLockEnabled,
        );
        if (mounted) setState(() {});
      }
    } else {
      final verified = await Navigator.push<bool>(
        context,
        LiquidGlassPageRoute(
          builder: (_) => LockScreen(
            securityService: sec,
            isVerifyingCurrentPin: true,
          ),
        ),
      );
      if (!mounted || verified != true) return;
      await sec.setAppLock(
        enabled: false,
        pin: '',
        biometric: false,
        immediate: false,
      );
      if (mounted) setState(() {});
    }
  }

  Future<void> _changePin() async {
    final sec = widget.securityService;
    if (sec == null) return;

    final pin = await Navigator.push<String>(
      context,
      LiquidGlassPageRoute(
        builder: (_) => LockScreen(securityService: sec, isSettingUpPin: true),
      ),
    );
    if (!mounted) return;

    if (pin != null && pin.length == 6) {
      await sec.setAppLock(
        enabled: true,
        pin: pin,
        biometric: widget.storageService.settings.isBiometricEnabled,
        immediate: widget.storageService.settings.isImmediateLockEnabled,
      );
      if (!mounted) return;
      setState(() {});
      LiquidGlassToastController.instance.showSuccess(
        'Passcode Updated',
        subtitle: '6-digit security PIN saved',
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final settings = widget.storageService.settings;
    final myIp = widget.networkService.myLocalIp ?? 'Discovering...';
    final isDark = LiquidGlassTheme.isDark(context);
    final ink = LiquidGlassTheme.ink(context);
    final inkMuted = LiquidGlassTheme.inkMuted(context);
    final accent = LiquidGlassTheme.primary;
    final accentInk = LiquidGlassTheme.accentInk(context);
    final glass = settings.glassStrength;

    final hPad = ResponsiveLayout.horizontalPadding(context);
    final dividerColor = isDark
        ? Colors.white.withValues(alpha: 0.10)
        : Colors.black.withValues(alpha: 0.08);

    final accentKeys = <String>['emerald', 'sapphire', 'amber', 'obsidian'];

    final sectionBuilders = <Widget Function()>[
      // 1. Device Identity
      () => _buildSectionCard(
              glass: glass,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _buildHeader(
                    icon: CupertinoIcons.device_phone_portrait,
                    title: 'Device Identity',
                    color: accentInk,
                    ink: ink,
                  ),
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      Expanded(
                        child: ClayTextField(
                          controller: _nameController,
                          hintText: 'Device Name (e.g., My Phone)',
                          prefixIcon: Icon(CupertinoIcons.pencil, color: accentInk, size: 19),
                          onSubmitted: _saveDeviceName,
                        ),
                      ),
                      const SizedBox(width: 10),
                      LiquidGlassProminentButton(
                        height: 46,
                        borderRadius: 18,
                        padding: const EdgeInsets.symmetric(horizontal: 18),
                        onTap: _saveDeviceName,
                        child: const Text(
                          'Save',
                          style: TextStyle(color: LiquidGlassTheme.mintMist, fontWeight: FontWeight.w800, fontSize: 13.5),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  if (settings.osDeviceName.trim().isNotEmpty &&
                      settings.osDeviceName.trim() != settings.deviceName.trim()) ...[
                    Row(
                      children: [
                        Icon(CupertinoIcons.bluetooth, size: 13.5, color: LiquidGlassTheme.semanticInk(context, LiquidGlassTheme.systemCyan)),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            'Phone / BT name: ${settings.osDeviceName.trim()}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: 12.2, fontWeight: FontWeight.w600, color: inkMuted),
                          ),
                        ),
                        const SizedBox(width: 8),
                        LiquidGlassTapButton(
                          height: 30,
                          borderRadius: 15,
                          padding: const EdgeInsets.symmetric(horizontal: 11),
                          stretchLimit: 0.0,
                          stretchIntensity: 0.0,
                          onTap: () {
                            _nameController.text = settings.osDeviceName.trim();
                            _saveDeviceName();
                          },
                          child: Text(
                            'Use',
                            style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w700, color: accentInk),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 6),
                  ],
                  Text(
                    'Broadcasted in real time to nearby devices on Wi-Fi LAN and Bluetooth Mesh.',
                    style: TextStyle(fontSize: 12.5, color: inkMuted, height: 1.35),
                  ),
                ],
              ),
            ),

      // 1b. Windows Desktop Tray & Login Startup (top-level so impossible to miss)
      if (Platform.isWindows)
        () => _buildSectionCard(
                glass: glass,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    _buildHeader(
                      icon: CupertinoIcons.desktopcomputer,
                      title: 'Desktop Tray & Autostart',
                      color: LiquidGlassTheme.systemGreen,
                      ink: ink,
                    ),
                    const SizedBox(height: 10),
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Container(
                          width: 34,
                          height: 34,
                          decoration: BoxDecoration(
                            color: LiquidGlassTheme.systemGreen
                                .withValues(alpha: isDark ? 0.22 : 0.14),
                            borderRadius: BorderRadius.circular(10),
                          ),
                          child: const Center(
                            child: Icon(
                              CupertinoIcons.checkmark_shield_fill,
                              color: LiquidGlassTheme.systemGreen,
                              size: 18,
                            ),
                          ),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                children: [
                                  Container(
                                    width: 7,
                                    height: 7,
                                    decoration: const BoxDecoration(
                                      color: LiquidGlassTheme.systemGreen,
                                      shape: BoxShape.circle,
                                    ),
                                  ),
                                  const SizedBox(width: 6),
                                  Flexible(
                                    child: Text(
                                      'Running in tray · Low power',
                                      style: TextStyle(
                                        fontSize: 13.8,
                                        fontWeight: FontWeight.w800,
                                        color: ink,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 3),
                              Text(
                                'Closing with × hides Tap Send to the Windows system tray (~0.06% idle CPU) and keeps Wi-Fi & BLE listening. Right-click the tray icon → Quit Tap Send to exit completely.',
                                style: TextStyle(
                                  fontSize: 11.8,
                                  color: inkMuted,
                                  height: 1.32,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                    Divider(height: 20, color: dividerColor),
                    _buildSwitchTile(
                      icon: CupertinoIcons.power,
                      iconColor: LiquidGlassTheme.systemCyan,
                      title: 'Start Minimized on Login',
                      subtitle:
                          'Launch silently to the system tray when you sign in to Windows so Tap Send stays ready after every restart.',
                      value: _startMinimizedAtLogin,
                      onChanged: (val) async {
                        final ok =
                            await NotificationService().setLaunchAtStartup(val);
                        if (!mounted) return;
                        if (ok) {
                          settings.startMinimizedAtLogin = val;
                          _updateSettings();
                          setState(() => _startMinimizedAtLogin = val);
                          LiquidGlassToastController.instance.showSuccess(
                            val ? 'Autostart Enabled' : 'Autostart Disabled',
                            subtitle: val
                                ? 'Tap Send will start quietly in the system tray on Windows login.'
                                : 'Tap Send will no longer auto-start on Windows login.',
                          );
                        } else {
                          LiquidGlassToastController.instance.showError(
                            'Could Not Update Autostart',
                            subtitle: 'Unable to update Windows startup registry entry.',
                          );
                        }
                      },
                    ),
                  ],
                ),
              ),

      // 2. Appearance, Dark/Light & Adaptive Liquid Glass Clarity
      () => _buildSectionCard(
              glass: glass,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      IOSAnimatedIcon(
                        kind: IOSSymbolKind.themeMode,
                        size: 22,
                        color: accentInk,
                        active: isDark,
                        isDark: isDark,
                      ),
                      const SizedBox(width: 9),
                      Expanded(
                        child: Text(
                          'Appearance & Theme',
                          style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800, color: ink),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  Text(
                    'Switch between Auto, Light, and Dark modes or adjust backdrop clarity and accent color.',
                    style: TextStyle(fontSize: 12.5, color: inkMuted, height: 1.35),
                  ),
                  const SizedBox(height: 14),
                  LiquidGlassSegmentedControl(
                    selectedValue: settings.themeMode,
                    accentColor: accent,
                    options: const [
                      LiquidGlassSegmentedOption(
                        value: 'system',
                        label: 'Auto',
                        icon: CupertinoIcons.circle_righthalf_fill,
                      ),
                      LiquidGlassSegmentedOption(
                        value: 'light',
                        label: 'Light',
                        icon: CupertinoIcons.sun_max_fill,
                      ),
                      LiquidGlassSegmentedOption(
                        value: 'dark',
                        label: 'Dark',
                        icon: CupertinoIcons.moon_fill,
                      ),
                    ],
                    onChanged: (mode) {
                      settings.themeMode = mode;
                      _updateSettings();
                      widget.onThemeChanged?.call();
                    },
                  ),
                  const SizedBox(height: 16),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Text(
                        'Surface Clarity',
                        style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700, color: ink),
                      ),
                      ValueListenableBuilder<double>(
                        valueListenable: _clarityNotifier,
                        builder: (context, g, _) => Text(
                          '${(g * 100).round()}%',
                          style: TextStyle(fontSize: 13, fontWeight: FontWeight.w800, color: accentInk),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  ValueListenableBuilder<double>(
                    valueListenable: _clarityNotifier,
                    builder: (context, g, _) => LiquidGlassSlider(
                      value: ((g - 0.25) / 0.75).clamp(0.0, 1.0),
                      activeColor: accent,
                      onChanged: (t) {
                        final next = (0.25 + t * 0.75).clamp(0.25, 1.0);
                        settings.glassStrength = next;
                        _clarityNotifier.value = next;
                        _clarityDebounceTimer?.cancel();
                        _clarityDebounceTimer = Timer(const Duration(milliseconds: 90), () {
                          if (!mounted) return;
                          widget.storageService.saveSettings();
                          widget.onThemeChanged?.call();
                        });
                      },
                    ),
                  ),
                  const SizedBox(height: 12),
                  Text(
                    'Accent Color',
                    style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700, color: ink),
                  ),
                  const SizedBox(height: 10),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: accentKeys.map((key) {
                      final palette = LiquidGlassTheme.accentPalettes[key]!;
                      final isSelected = settings.accentColorKey == key ||
                          (key == 'sapphire' && settings.accentColorKey == 'blue');
                      return RubberElasticTap(
                        pressedScale: 0.91,
                        rubberSquashRatio: 0.38,
                        borderRadius: BorderRadius.circular(16),
                        semanticLabel: palette.name,
                        onTap: () {
                          HapticFeedback.selectionClick();
                          ClayTheme.activeAccentKey = key;
                          LiquidGlassTheme.activeAccentKey = key;
                          settings.accentColorKey = key;
                          _updateSettings();
                          widget.onThemeChanged?.call();
                        },
                        child: Container(
                          padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 7),
                          decoration: BoxDecoration(
                            color: isSelected
                                ? palette.primary.withValues(alpha: isDark ? 0.26 : 0.14)
                                : (isDark
                                    ? Colors.white.withValues(alpha: 0.06)
                                    : LiquidGlassTheme.obsidianBlack.withValues(alpha: 0.04)),
                            borderRadius: BorderRadius.circular(16),
                            border: Border.all(
                              color: isSelected
                                  ? palette.light
                                  : (isDark
                                      ? Colors.white.withValues(alpha: 0.12)
                                      : LiquidGlassTheme.obsidianBlack.withValues(alpha: 0.08)),
                              width: isSelected ? 1.5 : 1.0,
                            ),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Container(
                                width: 13,
                                height: 13,
                                decoration: BoxDecoration(
                                  color: palette.primary,
                                  shape: BoxShape.circle,
                                ),
                              ),
                              const SizedBox(width: 6),
                              Text(
                                palette.name,
                                style: TextStyle(
                                  fontSize: 12.5,
                                  fontWeight: isSelected ? FontWeight.w800 : FontWeight.w600,
                                  color: isSelected ? (isDark ? palette.light : palette.dark) : ink,
                                ),
                              ),
                            ],
                          ),
                        ),
                      );
                    }).toList(),
                  ),
                ],
              ),
            ),

      // 3. Optional Hybrid Connectivity (Wi-Fi + Bluetooth LE Mesh)
      () => _buildSectionCard(
              glass: glass,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      IOSAnimatedIcon(
                        kind: IOSSymbolKind.bluetooth,
                        size: 22,
                        color: settings.isBluetoothHybridEnabled
                            ? LiquidGlassTheme.systemCyan
                            : accentInk,
                        active: settings.isBluetoothHybridEnabled,
                        animatePulse: false,
                        isDark: isDark,
                      ),
                      const SizedBox(width: 9),
                      Expanded(
                        child: Text(
                          'Hybrid Transport & Bluetooth Mesh',
                          style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800, color: ink),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  Text(
                    'Hybrid connects instantly over high-speed Wi-Fi LAN and switches automatically to off-grid Bluetooth Mesh chat when Wi-Fi is away.',
                    style: TextStyle(fontSize: 12.5, color: inkMuted, height: 1.35),
                  ),
                  const SizedBox(height: 14),
                  LiquidGlassSegmentedControl(
                    selectedValue: settings.transportMode,
                    accentColor: settings.transportMode == 'bluetooth'
                        ? LiquidGlassTheme.systemCyan
                        : accent,
                    options: const [
                      LiquidGlassSegmentedOption(
                        value: 'hybrid',
                        label: 'Hybrid',
                        icon: CupertinoIcons.arrow_branch,
                      ),
                      LiquidGlassSegmentedOption(
                        value: 'wifi',
                        label: 'Wi-Fi',
                        icon: CupertinoIcons.wifi,
                      ),
                      LiquidGlassSegmentedOption(
                        value: 'bluetooth',
                        label: 'BLE Mesh',
                        icon: CupertinoIcons.bluetooth,
                      ),
                    ],
                    onChanged: (mode) async {
                      settings.transportMode = mode;
                      _updateSettings();
                      try {
                        if (mode == 'wifi') {
                          await widget.bleService?.stop();
                          await NativeAudioService.unregisterBleWake();
                        } else {
                          final knownPeersMap = <String, String>{
                            for (final p in widget.storageService.getKnownPeersSync())
                              if (p.hasApp && p.id.isNotEmpty) p.id: p.name,
                          };
                          await NativeAudioService.registerBleWake(
                            deviceId: settings.deviceId,
                            deviceName: settings.deviceName,
                            httpPort: settings.httpPort,
                            peers: knownPeersMap,
                          );
                          await widget.bleService?.syncConfiguration();
                          await widget.bleService?.start(requestPermissions: true);
                          await widget.bleService?.broadcastAnnouncement(localIp: widget.networkService.myLocalIp);
                        }
                      } catch (e) {
                        if (mounted) {
                          LiquidGlassToastController.instance.showError(
                            'Transport Switch Failed',
                            subtitle: '$e',
                          );
                        }
                      }
                      if (mounted) setState(() {});
                    },
                  ),
                  if (widget.bleService != null) ...[
                    const SizedBox(height: 12),
                    ListenableBuilder(
                      listenable: widget.bleService!,
                      builder: (context, _) {
                        final ble = widget.bleService!;
                        final isMeshOn = ble.isRunning;
                        final statusLabel = !settings.isBluetoothHybridEnabled
                            ? 'Bluetooth Mesh Paused (Wi-Fi Only mode)'
                            : (isMeshOn
                                ? 'Bluetooth LE Mesh Active (${ble.connectedLinkCount} direct link${ble.connectedLinkCount == 1 ? '' : 's'})'
                                : 'BLE Status: ${ble.status.name}');
                        final baseColor = isMeshOn
                            ? LiquidGlassTheme.systemGreen
                            : (settings.isBluetoothHybridEnabled
                                ? LiquidGlassTheme.systemOrange
                                : inkMuted);
                        final statusColor = isDark
                            ? baseColor
                            : Color.lerp(baseColor, LiquidGlassTheme.obsidianPine, 0.32)!;
                        return Row(
                          children: [
                            Container(
                              width: 8,
                              height: 8,
                              decoration: BoxDecoration(color: statusColor, shape: BoxShape.circle),
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                statusLabel,
                                style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: statusColor),
                              ),
                            ),
                          ],
                        );
                      },
                    ),
                  ],
                  if (Platform.isAndroid && settings.isBluetoothHybridEnabled) ...[
                    Divider(height: 20, color: dividerColor),
                    _buildSwitchTile(
                      icon: CupertinoIcons.antenna_radiowaves_left_right,
                      iconColor: LiquidGlassTheme.systemCyan,
                      title: '24/7 Off-Grid BLE Service',
                      subtitle:
                          'Keep Bluetooth Mesh active after closing Tap Send (shows a quiet ongoing Android notification and uses slightly more battery).',
                      value: settings.persistentBleService,
                      onChanged: (val) async {
                        settings.persistentBleService = val;
                        _updateSettings();
                        await NativeAudioService.setBleMeshPersistent(
                          val && settings.isBluetoothHybridEnabled,
                        );
                        if (val && widget.bleService != null && !widget.bleService!.isRunning) {
                          await widget.bleService!.start(requestPermissions: true);
                          await widget.bleService!.broadcastAnnouncement(
                            localIp: widget.networkService.myLocalIp,
                          );
                        }
                        if (mounted) setState(() {});
                      },
                    ),
                  ],
                ],
              ),
            ),

      // 4. App Security & Biometrics
      if (widget.securityService != null)
        () => _buildSectionCard(
                glass: glass,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    _buildHeader(
                      icon: CupertinoIcons.lock_shield_fill,
                      title: 'App Lock & Security',
                      color: accentInk,
                      ink: ink,
                    ),
                    const SizedBox(height: 6),
                    Text(
                      'Protect local chats & transfers with a 6-digit passcode or biometrics.',
                      style: TextStyle(fontSize: 12.5, color: inkMuted),
                    ),
                    const SizedBox(height: 12),
                    Divider(height: 20, color: dividerColor),
                    _buildActionTile(
                      icon: CupertinoIcons.checkmark_shield_fill,
                      iconColor: settings.trustedPeerTokens.isNotEmpty
                          ? LiquidGlassTheme.systemGreen
                          : LiquidGlassTheme.systemBlue,
                      title: 'Trusted Devices (${settings.trustedPeerTokens.length})',
                      subtitle: settings.trustedPeerTokens.isNotEmpty
                          ? 'Paired devices auto-accept even with Ask Accept ON. Tap to revoke all.'
                          : 'Use "Accept & Trust" on a file request to pair a device securely.',
                      onTap: () {
                        if (settings.trustedPeerTokens.isEmpty) {
                          LiquidGlassToastController.instance.showInfo(
                            'No Trusted Devices',
                            subtitle: 'Keep Ask Accept ON and tap "Accept & Trust" for your own devices.',
                          );
                          return;
                        }
                        final count = settings.trustedPeerTokens.length;
                        settings.trustedPeerTokens.clear();
                        _updateSettings();
                        LiquidGlassToastController.instance.showSuccess(
                          'Trusted Devices Cleared',
                          subtitle: 'Removed $count paired ${count == 1 ? 'device' : 'devices'}',
                        );
                      },
                    ),
                    Divider(height: 20, color: dividerColor),
                    _buildSwitchTile(
                      icon: CupertinoIcons.lock_fill,
                      iconColor: LiquidGlassTheme.systemOrange,
                      title: 'Require App Passcode',
                      subtitle: 'Ask for 6-digit PIN when opening Tap Send.',
                      value: settings.isAppLockEnabled,
                      onChanged: _handleAppLockToggle,
                    ),
                    if (settings.isAppLockEnabled) ...[
                      Divider(height: 20, color: dividerColor),
                      _buildSwitchTile(
                        icon: CupertinoIcons.clock_fill,
                        iconColor: LiquidGlassTheme.systemBlue,
                        title: 'Immediate Lock',
                        subtitle: 'Lock immediately when app moves to background.',
                        value: settings.isImmediateLockEnabled,
                        onChanged: (val) {
                          settings.isImmediateLockEnabled = val;
                          _updateSettings();
                        },
                      ),
                      if (widget.securityService!.canCheckBiometrics) ...[
                        Divider(height: 20, color: dividerColor),
                        _buildSwitchTile(
                          icon: CupertinoIcons.viewfinder,
                          iconColor: accentInk,
                          title: 'Fingerprint / Face Unlock',
                          subtitle: 'Use biometric unlock alongside passcode.',
                          value: settings.isBiometricEnabled,
                          onChanged: (val) {
                            settings.isBiometricEnabled = val;
                            _updateSettings();
                          },
                        ),
                      ],
                      const SizedBox(height: 14),
                      Center(
                        child: LiquidGlassTapButton(
                          height: 42,
                          borderRadius: 21,
                          padding: const EdgeInsets.symmetric(horizontal: 18),
                          onTap: _changePin,
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(CupertinoIcons.arrow_2_circlepath, size: 15, color: accentInk),
                              const SizedBox(width: 8),
                              Text(
                                'Change 6-Digit Passcode',
                                style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: accentInk),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              ),

      // 5. Automation & Permissions
      () => _buildSectionCard(
              glass: glass,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _buildHeader(
                    icon: CupertinoIcons.bolt_fill,
                    title: 'Automation & Behavior',
                    color: accentInk,
                    ink: ink,
                  ),
                  const SizedBox(height: 12),
                  if (Platform.isAndroid || Platform.isIOS) ...[
                    _buildSwitchTile(
                      icon: CupertinoIcons.radiowaves_right,
                      iconColor: LiquidGlassTheme.systemGreen,
                      title: 'Run in Background',
                      subtitle: 'Keep background Wi-Fi sync active for instant messages, files & call alerts.',
                      value: settings.runInBackground,
                      onChanged: (val) {
                        settings.runInBackground = val;
                        _updateSettings();
                        if (val) {
                          NativeAudioService.startBackgroundService();
                        } else {
                          NativeAudioService.stopBackgroundService();
                        }
                      },
                    ),
                    Divider(height: 20, color: dividerColor),
                  ],
                  _buildSwitchTile(
                    icon: CupertinoIcons.arrow_down_doc_fill,
                    iconColor: LiquidGlassTheme.systemBlue,
                    title: 'Auto-Accept Files',
                    subtitle: 'Save incoming files immediately without showing an approval popup.',
                    value: settings.autoAcceptFiles,
                    onChanged: (val) {
                      settings.autoAcceptFiles = val;
                      _updateSettings();
                    },
                  ),
                  Divider(height: 20, color: dividerColor),
                  _buildSwitchTile(
                    icon: CupertinoIcons.phone_fill_arrow_down_left,
                    iconColor: accentInk,
                    title: 'Auto-Answer Calls',
                    subtitle: 'Connect incoming voice calls immediately in Intercom mode (video calls always ring).',
                    value: settings.autoAnswerCalls,
                    onChanged: (val) {
                      settings.autoAnswerCalls = val;
                      _updateSettings();
                    },
                  ),
                  Divider(height: 20, color: dividerColor),
                  _buildSwitchTile(
                    icon: CupertinoIcons.bell_slash_fill,
                    iconColor: LiquidGlassTheme.systemRed,
                    title: 'Silent Ringer',
                    subtitle: 'Mute incoming ringtone sound.',
                    value: settings.mutedRinger,
                    onChanged: (val) {
                      settings.mutedRinger = val;
                      _updateSettings();
                    },
                  ),
                  if (Platform.isAndroid) ...[
                    Divider(height: 20, color: dividerColor),
                    _buildActionTile(
                      icon: CupertinoIcons.battery_charging,
                      iconColor: _isBatteryIgnored
                          ? LiquidGlassTheme.systemGreen
                          : LiquidGlassTheme.systemOrange,
                      title: 'Background Battery Access',
                      subtitle: _isBatteryIgnored
                          ? 'Unrestricted — calls & chats arrive without Android sleep delay.'
                          : 'Tap to allow unrestricted background delivery.',
                      onTap: () async {
                        await _refreshBatteryStatus();
                        if (_isBatteryIgnored) {
                          if (!mounted) return;
                          LiquidGlassToastController.instance.showSuccess(
                            'Background Battery Unrestricted',
                            subtitle: 'Already allowed for instant background calls & chats.',
                          );
                          return;
                        }
                        final launched =
                            await NativeAudioService.requestIgnoreBatteryOptimizations();
                        await _refreshBatteryStatus();
                        if (!launched && !_isBatteryIgnored && mounted) {
                          LiquidGlassToastController.instance.showInfo(
                            'Battery Settings',
                            subtitle: 'Set Tap Send battery usage to Unrestricted in Android Settings',
                          );
                        }
                      },
                    ),
                  ],
                ],
              ),
            ),

      // 5b. Video Call Quality (All Platforms)
      () => _buildSectionCard(
              glass: glass,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _buildHeader(
                    icon: CupertinoIcons.videocam_fill,
                    title: 'Video Call Quality',
                    color: accentInk,
                    ink: ink,
                  ),
                  const SizedBox(height: 6),
                  Text(
                    'Pick target resolution and frame rate for outgoing video calls. Falls back automatically if your camera lacks the selected mode.',
                    style: TextStyle(fontSize: 12.5, color: inkMuted, height: 1.35),
                  ),
                  const SizedBox(height: 14),
                  Text(
                    'Resolution',
                    style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700, color: ink),
                  ),
                  const SizedBox(height: 8),
                  LiquidGlassSegmentedControl(
                    selectedValue: settings.videoResolution,
                    accentColor: accent,
                    options: const [
                      LiquidGlassSegmentedOption(
                        value: '480p',
                        label: '480p',
                      ),
                      LiquidGlassSegmentedOption(
                        value: '720p',
                        label: '720p',
                      ),
                      LiquidGlassSegmentedOption(
                        value: '1080p',
                        label: '1080p',
                      ),
                    ],
                    onChanged: (res) {
                      settings.videoResolution = res;
                      _updateSettings();
                      CallService.notifyQualitySettingsChanged();
                    },
                  ),
                  const SizedBox(height: 14),
                  Text(
                    'Frame Rate',
                    style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700, color: ink),
                  ),
                  const SizedBox(height: 8),
                  LiquidGlassSegmentedControl(
                    selectedValue: '${settings.videoFps}',
                    accentColor: accent,
                    options: const [
                      LiquidGlassSegmentedOption(
                        value: '15',
                        label: '15 FPS',
                      ),
                      LiquidGlassSegmentedOption(
                        value: '30',
                        label: '30 FPS',
                      ),
                      LiquidGlassSegmentedOption(
                        value: '60',
                        label: '60 FPS',
                      ),
                    ],
                    onChanged: (fpsRaw) {
                      settings.videoFps = int.tryParse(fpsRaw) ?? 30;
                      _updateSettings();
                      CallService.notifyQualitySettingsChanged();
                    },
                  ),
                  const SizedBox(height: 10),
                  Text(
                    Platform.isWindows
                        ? 'Target: ${settings.videoResolution} · ${settings.videoFps} FPS (Media Foundation; actual max depends on webcam hardware)'
                        : 'Target: ${settings.videoResolution} · ${settings.videoFps} FPS (applies live; actual max depends on camera hardware)',
                    style: TextStyle(fontSize: 11.8, color: inkMuted),
                  ),
                ],
              ),
            ),

      // 6. Download Location
      () => _buildSectionCard(
              glass: glass,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _buildHeader(
                    icon: CupertinoIcons.folder_fill,
                    title: 'Download Location',
                    color: accentInk,
                    ink: ink,
                  ),
                  const SizedBox(height: 10),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                    decoration: BoxDecoration(
                      color: isDark
                          ? Colors.white.withValues(alpha: 0.06)
                          : Colors.black.withValues(alpha: 0.05),
                      borderRadius: BorderRadius.circular(14),
                    ),
                    child: Row(
                      children: [
                        Expanded(
                          child: Text(
                            settings.saveDirectory.isNotEmpty
                                ? settings.saveDirectory
                                : 'Default (Downloads/Tap Send)',
                            style: TextStyle(fontSize: 12.2, fontFamily: 'monospace', color: ink),
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        const SizedBox(width: 8),
                        LiquidGlassTapButton(
                          height: 36,
                          borderRadius: 14,
                          padding: const EdgeInsets.symmetric(horizontal: 14),
                          onTap: _pickDirectory,
                          child: Text(
                            'Change',
                            style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: accentInk),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),

      // 7. Network Telemetry
      () => _buildSectionCard(
              glass: glass,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _buildHeader(
                    icon: CupertinoIcons.wifi,
                    title: 'Network Telemetry',
                    color: accentInk,
                    ink: ink,
                  ),
                  const SizedBox(height: 12),
                  _buildInfoRow('Local IP Address', myIp),
                  _buildInfoRow('HTTP / Streaming Port', '${settings.httpPort}'),
                  _buildInfoRow('Discovery Beacon Port', '${settings.beaconPort}'),
                  _buildInfoRow('Transport Stack', settings.transportMode.toUpperCase()),
                  const SizedBox(height: 10),
                  Center(
                    child: LiquidGlassTapButton(
                      height: 42,
                      borderRadius: 21,
                      padding: const EdgeInsets.symmetric(horizontal: 18),
                      onTap: () async {
                        if (_rotateController.isAnimating) return;
                        _rotateController.repeat();
                        try {
                          await widget.networkService.updateLocalIp();
                          widget.networkService.broadcastNow();
                          await widget.bleService?.broadcastAnnouncement(
                            localIp: widget.networkService.myLocalIp,
                          );
                          await Future.delayed(const Duration(milliseconds: 1000));
                          if (!mounted) return;
                          LiquidGlassToastController.instance.showSuccess(
                            'Connection Refreshed',
                            subtitle: 'Wi-Fi LAN & Bluetooth mesh scanned',
                          );
                        } catch (e) {
                          if (mounted) {
                            LiquidGlassToastController.instance.showError(
                              'Refresh Failed',
                              subtitle: '$e',
                            );
                          }
                        } finally {
                          if (mounted) {
                            _rotateController.stop();
                            _rotateController.reset();
                            setState(() {});
                          }
                        }
                      },
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          RotationTransition(
                            turns: _rotateController,
                            child: Icon(CupertinoIcons.arrow_clockwise, size: 17, color: accentInk),
                          ),
                          const SizedBox(width: 7),
                          Text(
                            'Refresh Connection',
                            style: TextStyle(fontWeight: FontWeight.w700, fontSize: 13, color: accentInk),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),

      // 8. Support & Legal (buttons opening iOS 27 draggable Liquid Glass sheets)
      () => _buildSectionCard(
              glass: glass,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _buildHeader(
                    icon: CupertinoIcons.doc_text_fill,
                    title: 'Support & Legal',
                    color: accentInk,
                    ink: ink,
                  ),
                  const SizedBox(height: 12),
                  _buildActionTile(
                    icon: CupertinoIcons.compass_fill,
                    iconColor: accentInk,
                    title: 'How It Works',
                    subtitle: 'Step-by-step guide to Wi-Fi & Bluetooth Mesh',
                    onTap: () => _openHowItWorksSheet(
                      isDark: isDark,
                      ink: ink,
                      inkMuted: inkMuted,
                      accent: accent,
                      accentInk: accentInk,
                    ),
                  ),
                  Divider(height: 20, color: dividerColor),
                  _buildActionTile(
                    icon: CupertinoIcons.question_circle_fill,
                    iconColor: LiquidGlassTheme.systemBlue,
                    title: 'Help Center & FAQs',
                    subtitle: 'Troubleshooting & quick answers',
                    onTap: () => _openHelpFaqSheet(
                      isDark: isDark,
                      ink: ink,
                      inkMuted: inkMuted,
                      accentInk: accentInk,
                    ),
                  ),
                  Divider(height: 20, color: dividerColor),
                  _buildActionTile(
                    icon: CupertinoIcons.hand_raised_fill,
                    iconColor: LiquidGlassTheme.systemGreen,
                    title: 'Privacy Policy',
                    subtitle: 'Zero-cloud local-first privacy commitment',
                    onTap: () => _openPrivacyPolicySheet(
                      isDark: isDark,
                      ink: ink,
                      inkMuted: inkMuted,
                      accentInk: accentInk,
                    ),
                  ),
                  Divider(height: 20, color: dividerColor),
                  _buildActionTile(
                    icon: CupertinoIcons.doc_text_fill,
                    iconColor: LiquidGlassTheme.systemCyan,
                    title: 'Terms & Conditions',
                    subtitle: 'License, usage rules & background behavior',
                    onTap: () => _openTermsSheet(
                      isDark: isDark,
                      ink: ink,
                      inkMuted: inkMuted,
                      accentInk: accentInk,
                    ),
                  ),
                ],
              ),
            ),

      // 10. Owner Watermark & Copyright Footer
      () => _buildOwnerWatermarkFooter(glass: glass, isDark: isDark, ink: ink, inkMuted: inkMuted, accent: accent, accentInk: accentInk),
    ];

    final bodyContent = Center(
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: ResponsiveLayout.contentMaxWidth(context)),
        child: ListView.builder(
          physics: GlassLockableScrollPhysics.platform(bouncingOnIos: Platform.isIOS),
          padding: EdgeInsets.fromLTRB(
            hPad,
            widget.embedInScaffold ? 8.0 : 12.0,
            hPad,
            (widget.embedInScaffold ? 28.0 : 112.0) +
                MediaQuery.viewInsetsOf(context).bottom,
          ),
          itemCount: sectionBuilders.length,
          itemBuilder: (context, index) {
            final isLast = index == sectionBuilders.length - 1;
            final bottomGap = isLast
                ? 0.0
                : (index == sectionBuilders.length - 2 ? 16.0 : 14.0);
            final card = sectionBuilders[index]();
            return bottomGap > 0
                ? Padding(padding: EdgeInsets.only(bottom: bottomGap), child: card)
                : card;
          },
        ),
      ),
    );

    if (!widget.embedInScaffold) {
      return bodyContent;
    }

    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        Navigator.pop(context, 'go_radar');
      },
      child: Scaffold(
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
                          onTap: () => Navigator.pop(context, 'go_radar'),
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
                        Text(
                          'Settings',
                          style: TextStyle(fontSize: 18, fontWeight: FontWeight.w800, color: ink),
                        ),
                      ],
                    ),
                  ),
                ),
                Expanded(child: RepaintBoundary(child: bodyContent)),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildSectionCard({required double glass, required Widget child}) {
    return RepaintBoundary(
      child: LiquidGlassSurface(
        borderRadius: 24,
        glassStrength: glass,
        liveBlur: false,
        clipBehavior: Clip.none,
        padding: const EdgeInsets.all(16),
        child: child,
      ),
    );
  }

  Widget _buildHeader({
    required IconData icon,
    required String title,
    required Color color,
    required Color ink,
  }) {
    return Row(
      children: [
        Icon(icon, color: color, size: 21),
        const SizedBox(width: 9),
        Expanded(
          child: Text(
            title,
            style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800, color: ink),
          ),
        ),
      ],
    );
  }

  Widget _buildSwitchTile({
    required IconData icon,
    required Color iconColor,
    required String title,
    required String subtitle,
    required bool value,
    required ValueChanged<bool> onChanged,
  }) {
    final ink = LiquidGlassTheme.ink(context);
    final inkMuted = LiquidGlassTheme.inkMuted(context);
    final isDark = LiquidGlassTheme.isDark(context);

    return Row(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        Container(
          width: 38,
          height: 38,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: iconColor.withValues(alpha: isDark ? 0.20 : 0.12),
            borderRadius: BorderRadius.circular(12),
          ),
          child: Icon(icon, color: iconColor, size: 19),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(title, style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.w700, color: ink)),
              const SizedBox(height: 2),
              Text(subtitle, style: TextStyle(fontSize: 12, color: inkMuted, height: 1.3)),
            ],
          ),
        ),
        const SizedBox(width: 10),
        LiquidGlassToggle(
          value: value,
          activeColor: LiquidGlassTheme.systemGreen,
          semanticLabel: title,
          onChanged: onChanged,
        ),
      ],
    );
  }

  Widget _buildActionTile({
    required IconData icon,
    required Color iconColor,
    required String title,
    required String subtitle,
    required VoidCallback onTap,
  }) {
    final ink = LiquidGlassTheme.ink(context);
    final inkMuted = LiquidGlassTheme.inkMuted(context);
    final isDark = LiquidGlassTheme.isDark(context);

    return RubberElasticTap(
      pressedScale: 0.96,
      rubberSquashRatio: 0.24,
      borderRadius: BorderRadius.circular(14),
      semanticLabel: title,
      onTap: () {
        HapticFeedback.selectionClick();
        onTap();
      },
      child: Row(
        children: [
          Container(
            width: 38,
            height: 38,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: iconColor.withValues(alpha: isDark ? 0.20 : 0.12),
              borderRadius: BorderRadius.circular(12),
            ),
            child: Icon(icon, color: iconColor, size: 19),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title, style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.w700, color: ink)),
                const SizedBox(height: 2),
                Text(subtitle, style: TextStyle(fontSize: 12, color: inkMuted, height: 1.3)),
              ],
            ),
          ),
          const SizedBox(width: 8),
          Icon(CupertinoIcons.chevron_right, size: 16, color: inkMuted),
        ],
      ),
    );
  }

  void _openHowItWorksSheet({
    required bool isDark,
    required Color ink,
    required Color inkMuted,
    required Color accent,
    required Color accentInk,
  }) {
    const steps = <({String numStr, IconData icon, String title, String desc})>[
      (
        numStr: '1',
        icon: CupertinoIcons.wifi,
        title: 'Connect Wi-Fi or Enable Bluetooth Mesh',
        desc: 'Join the same local Wi-Fi router / hotspot, or switch to Hybrid BLE / BLE Mesh mode to discover devices without internet.',
      ),
      (
        numStr: '2',
        icon: CupertinoIcons.dot_radiowaves_left_right,
        title: 'Scan Live on the Radar Tab',
        desc: 'Open Radar to see real-time connected phones, tablets, and PCs (excluding the router). Tap any device to chat, send files, or call.',
      ),
      (
        numStr: '3',
        icon: CupertinoIcons.arrow_up_arrow_down_circle_fill,
        title: 'Direct Transfers with 30-Min Auto-Resume',
        desc: 'If a large transfer pauses or disconnects, partial bytes remain cached for 30 minutes. Sending that same file again automatically resumes cleanly.',
      ),
      (
        numStr: '4',
        icon: CupertinoIcons.bell_circle_fill,
        title: 'Private Standby Wake & Local Push',
        desc: 'Nearby known devices whose app is closed still receive background wake signals and push notifications—all with zero cloud servers.',
      ),
    ];

    showLiquidGlassInfoSheet(
      context: context,
      icon: CupertinoIcons.compass_fill,
      accentColor: accent,
      title: 'How It Works',
      subtitle: 'Step-by-step guide',
      bodyBuilder: (_) => Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (int i = 0; i < steps.length; i++) ...[
            if (i > 0) const SizedBox(height: 10),
            Container(
              padding: const EdgeInsets.all(13),
              decoration: BoxDecoration(
                color: isDark
                    ? Colors.white.withValues(alpha: 0.05)
                    : LiquidGlassTheme.obsidianBlack.withValues(alpha: 0.035),
                borderRadius: BorderRadius.circular(18),
                border: Border.all(
                  color: isDark
                      ? Colors.white.withValues(alpha: 0.09)
                      : LiquidGlassTheme.obsidianBlack.withValues(alpha: 0.06),
                ),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Container(
                    width: 28,
                    height: 28,
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      color: accent.withValues(alpha: isDark ? 0.28 : 0.16),
                      shape: BoxShape.circle,
                    ),
                    child: Text(
                      steps[i].numStr,
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w800,
                        color: accentInk,
                      ),
                    ),
                  ),
                  const SizedBox(width: 11),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Icon(steps[i].icon, size: 14, color: accentInk),
                            const SizedBox(width: 6),
                            Expanded(
                              child: Text(
                                steps[i].title,
                                style: TextStyle(
                                  fontSize: 13.8,
                                  fontWeight: FontWeight.w700,
                                  color: ink,
                                ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 4),
                        Text(
                          steps[i].desc,
                          style: TextStyle(
                            fontSize: 12.5,
                            color: inkMuted,
                            height: 1.42,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }

  void _openHelpFaqSheet({
    required bool isDark,
    required Color ink,
    required Color inkMuted,
    required Color accentInk,
  }) {
    const faqs = <({String q, String a})>[
      (
        q: 'Why is a nearby phone missing from the Radar list?',
        a: 'Confirm both devices share the same Wi-Fi network (and AP Isolation is disabled on your router) or have Bluetooth & Location permissions granted for BLE Mesh discovery.',
      ),
      (
        q: 'How does interrupted file auto-resume work?',
        a: 'Incoming file slices are held securely in a local 30-minute resume cache. Whether you tap Retry on the bubble or pick and send that exact same file again, transfer continues right from the saved byte offset.',
      ),
      (
        q: 'What happens if I delete a received file from storage?',
        a: 'Tap Send links directly to the saved file on your device rather than uploading copies to cloud storage. If you remove it from Files/Gallery, tapping the bubble detects it and alerts "File Not Found".',
      ),
      (
        q: 'Can messages and calls work without the other app open?',
        a: 'Yes. Known peers over Wi-Fi + Bluetooth Wake receive hardware wake pulses so notifications appear even when the app is closed.',
      ),
      (
        q: 'How does Bluetooth Mesh messaging work without Wi-Fi?',
        a: 'Turn Bluetooth ON on both devices and set Transport Mode to Hybrid or BLE Mesh. Peers discover each other via BLE GATT and relay text messages & delivery receipts directly.',
      ),
      (
        q: 'Is Tap Send open source?',
        a: 'Yes. Tap Send is free, open-source software licensed under the MIT License. Browse, audit, fork, or build from source at github.com/anuraaag23/tapsend.',
      ),
      (
        q: 'How do I install Tap Send on iPhone / iPad (iOS) or Linux?',
        a: 'On iOS, download the unsigned .ipa from GitHub Releases and sideload it with Sideloadly, AltStore, or SideStore (enable Developer Mode on iOS 16+, Trust your Apple ID profile in VPN & Device Management, and grant Local Network access; free Apple IDs re-sign every 7 days). On Linux x64, extract the .tar.gz and run ./install.sh.',
      ),
    ];

    int? expandedIndex = 0;
    showLiquidGlassInfoSheet(
      context: context,
      icon: CupertinoIcons.question_circle_fill,
      accentColor: LiquidGlassTheme.systemBlue,
      title: 'Help Center & FAQs',
      subtitle: 'Tap any question for details',
      bodyBuilder: (_) => StatefulBuilder(
        builder: (ctx, setSheetState) => Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (int i = 0; i < faqs.length; i++) ...[
              if (i > 0)
                Divider(
                  height: 16,
                  color: isDark
                      ? Colors.white.withValues(alpha: 0.08)
                      : LiquidGlassTheme.obsidianBlack.withValues(alpha: 0.06),
                ),
              Material(
                type: MaterialType.transparency,
                child: InkWell(
                  borderRadius: BorderRadius.circular(14),
                  onTap: () {
                    HapticFeedback.selectionClick();
                    setSheetState(() {
                      expandedIndex = expandedIndex == i ? null : i;
                    });
                  },
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 7, horizontal: 4),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Expanded(
                              child: Text(
                                faqs[i].q,
                                style: TextStyle(
                                  fontSize: 13.8,
                                  fontWeight: FontWeight.w700,
                                  color: ink,
                                ),
                              ),
                            ),
                            const SizedBox(width: 8),
                            AnimatedRotation(
                              turns: expandedIndex == i ? 0.25 : 0.0,
                              duration: const Duration(milliseconds: 220),
                              curve: Curves.easeOutCubic,
                              child: Icon(
                                CupertinoIcons.chevron_right,
                                size: 15,
                                color: expandedIndex == i ? accentInk : inkMuted,
                              ),
                            ),
                          ],
                        ),
                        AnimatedSize(
                          duration: const Duration(milliseconds: 220),
                          curve: Curves.easeOutCubic,
                          alignment: Alignment.topLeft,
                          child: expandedIndex == i
                              ? Padding(
                                  padding: const EdgeInsets.only(top: 7, right: 8),
                                  child: Text(
                                    faqs[i].a,
                                    style: TextStyle(
                                      fontSize: 12.6,
                                      color: inkMuted,
                                      height: 1.44,
                                    ),
                                  ),
                                )
                              : const SizedBox(width: double.infinity, height: 0),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ],
            const SizedBox(height: 14),
            Divider(
              height: 1,
              color: isDark
                  ? Colors.white.withValues(alpha: 0.12)
                  : LiquidGlassTheme.obsidianBlack.withValues(alpha: 0.10),
            ),
            const SizedBox(height: 14),
            Align(
              alignment: Alignment.centerLeft,
              child: Text(
                'LINKS & REPORT AN ISSUE',
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w800,
                  letterSpacing: 0.8,
                  color: inkMuted,
                ),
              ),
            ),
            const SizedBox(height: 10),
            _buildHelpContactRow(
              isDark: isDark,
              ink: ink,
              inkMuted: inkMuted,
              icon: CupertinoIcons.chevron_left_slash_chevron_right,
              accent: accentInk,
              title: 'GitHub',
              value: 'https://github.com/anuraaag23',
              launchUrl: 'https://github.com/anuraaag23',
              copyToast: 'GitHub link copied',
            ),
            const SizedBox(height: 8),
            _buildHelpContactRow(
              isDark: isDark,
              ink: ink,
              inkMuted: inkMuted,
              icon: CupertinoIcons.mail_solid,
              accent: LiquidGlassTheme.systemBlue,
              title: 'Report an Issue',
              value: 'itsryperhere@gmail.com',
              launchUrl: 'mailto:itsryperhere@gmail.com?subject=Tap%20Send%20Issue%20Report',
              copyToast: 'Email copied',
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildHelpContactRow({
    required bool isDark,
    required Color ink,
    required Color inkMuted,
    required IconData icon,
    required Color accent,
    required String title,
    required String value,
    required String launchUrl,
    required String copyToast,
  }) {
    Future<void> copyValue() async {
      HapticFeedback.selectionClick();
      await Clipboard.setData(ClipboardData(text: value));
      LiquidGlassToastController.instance.showSuccess(
        copyToast,
        subtitle: value,
      );
    }

    Future<void> openValue() async {
      HapticFeedback.selectionClick();
      final launched = await NativeAudioService.openExternalUrl(launchUrl);
      if (!launched) {
        await copyValue();
      }
    }

    return Container(
      decoration: BoxDecoration(
        color: isDark
            ? Colors.white.withValues(alpha: 0.05)
            : LiquidGlassTheme.obsidianBlack.withValues(alpha: 0.04),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(
          color: isDark
              ? Colors.white.withValues(alpha: 0.09)
              : LiquidGlassTheme.obsidianBlack.withValues(alpha: 0.08),
        ),
      ),
      child: Material(
        type: MaterialType.transparency,
        child: InkWell(
          borderRadius: BorderRadius.circular(14),
          onTap: openValue,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(10, 9, 6, 9),
            child: Row(
              children: [
                Container(
                  width: 34,
                  height: 34,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    color: accent.withValues(alpha: isDark ? 0.20 : 0.12),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Icon(icon, size: 17, color: accent),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        title,
                        style: TextStyle(
                          fontSize: 13.4,
                          fontWeight: FontWeight.w700,
                          color: ink,
                        ),
                      ),
                      const SizedBox(height: 1),
                      Text(
                        value,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11.8,
                          color: inkMuted,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 4),
                IconButton(
                  tooltip: 'Copy $title',
                  visualDensity: VisualDensity.compact,
                  constraints: const BoxConstraints(minWidth: 36, minHeight: 36),
                  onPressed: copyValue,
                  icon: Icon(
                    CupertinoIcons.doc_on_doc,
                    size: 16,
                    color: inkMuted,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  void _openPrivacyPolicySheet({
    required bool isDark,
    required Color ink,
    required Color inkMuted,
    required Color accentInk,
  }) {
    const sections = <({IconData icon, String heading, String body})>[
      (
        icon: CupertinoIcons.lock_shield_fill,
        heading: 'Zero Cloud Servers & Zero Tracking',
        body: 'Tap Send works exclusively peer-to-peer over your local Wi-Fi network and Bluetooth LE Mesh. There are no accounts, no analytics SDKs, no ads, and no cloud servers storing your chats, files, or calls.',
      ),
      (
        icon: CupertinoIcons.arrow_left_right_circle_fill,
        heading: 'Direct Peer-to-Peer Transfers',
        body: 'Messages, files, voice audio, and video streams travel directly between your devices. Incomplete incoming files are cached locally on the receiving device for up to 30 minutes to enable auto-resume, then cleaned up automatically.',
      ),
      (
        icon: CupertinoIcons.device_phone_portrait,
        heading: 'Device Identity & Discovery',
        body: 'Your chosen display name (and optional phone/Bluetooth OS name for Tap Send peers) is broadcast solely to nearby devices on your local network or Bluetooth range so peers can identify you. Friendly names for non-app devices use standard mDNS/Bonjour, Cast, and UPnP/SSDP labels strictly on private local (RFC1918) networks.',
      ),
      (
        icon: CupertinoIcons.mic_fill,
        heading: 'Camera, Microphone & Permissions',
        body: 'Microphone and camera access are used strictly during active calls you place or accept and never recorded or uploaded. Location/Bluetooth/Storage permissions are used only for LAN/BLE discovery and saving received files.',
      ),
      (
        icon: CupertinoIcons.trash_fill,
        heading: 'Full Control & Deletion',
        body: 'You can clear any conversation, delete chats permanently, remove received files from device storage, or enable an App Lock passcode/biometrics at any time.',
      ),
      (
        icon: CupertinoIcons.desktopcomputer,
        heading: 'Background Tray, Startup & Optional 24/7 BLE',
        body: 'On Windows, closing with × hides Tap Send to the system tray at ultra-low idle CPU (~0.06%) with no cloud uploads. Start Minimized on Login (default OFF) stores a single per-user HKCU Run entry (--minimized) and removes it when disabled. On Android, the 24/7 Off-Grid BLE Service is optional (default OFF) and shows a quiet ongoing notification only when enabled. On iOS and Linux, OS background limits apply.',
      ),
    ];

    showLiquidGlassInfoSheet(
      context: context,
      icon: CupertinoIcons.hand_raised_fill,
      accentColor: LiquidGlassTheme.systemGreen,
      title: 'Privacy Policy',
      subtitle: 'Last updated December 2026',
      bodyBuilder: (_) => Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (int i = 0; i < sections.length; i++) ...[
            if (i > 0) const SizedBox(height: 11),
            Container(
              padding: const EdgeInsets.all(13),
              decoration: BoxDecoration(
                color: isDark
                    ? Colors.white.withValues(alpha: 0.05)
                    : LiquidGlassTheme.obsidianBlack.withValues(alpha: 0.035),
                borderRadius: BorderRadius.circular(18),
                border: Border.all(
                  color: isDark
                      ? Colors.white.withValues(alpha: 0.09)
                      : LiquidGlassTheme.obsidianBlack.withValues(alpha: 0.06),
                ),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(
                    sections[i].icon,
                    size: 18,
                    color: LiquidGlassTheme.semanticInk(context, LiquidGlassTheme.systemGreen),
                  ),
                  const SizedBox(width: 11),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          sections[i].heading,
                          style: TextStyle(
                            fontSize: 13.8,
                            fontWeight: FontWeight.w700,
                            color: ink,
                          ),
                        ),
                        const SizedBox(height: 4),
                        Text(
                          sections[i].body,
                          style: TextStyle(
                            fontSize: 12.5,
                            color: inkMuted,
                            height: 1.44,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ],
          const SizedBox(height: 12),
          Center(
            child: Text(
              '© 2026 Anurag · MIT License · Local P2P Engine',
              style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600, color: accentInk),
            ),
          ),
        ],
      ),
    );
  }

  void _openTermsSheet({
    required bool isDark,
    required Color ink,
    required Color inkMuted,
    required Color accentInk,
  }) {
    const sections = <({IconData icon, String heading, String body})>[
      (
        icon: CupertinoIcons.checkmark_shield_fill,
        heading: 'License & Permitted Use',
        body: 'Tap Send is free, open-source software licensed under the MIT License. You may inspect, use, copy, modify, and redistribute the source code in accordance with the license text (copyright notice and permission notice included).',
      ),
      (
        icon: CupertinoIcons.wifi,
        heading: 'Local-Only Transfers & Responsibility',
        body: 'All chats, files, and calls move directly over your local Wi-Fi or optional Bluetooth LE Mesh with zero cloud moderation. Only use Tap Send on trusted private Wi-Fi networks or hotspots, and ensure consent before sharing files or calling.',
      ),
      (
        icon: CupertinoIcons.power,
        heading: 'Background Operation & OS Limits',
        body: 'On Windows, × hides Tap Send to the system tray; choosing Quit Tap Send stops all listeners because Windows cannot wake an exited desktop app from local packets. Start Minimized on Login (Windows) and 24/7 Off-Grid BLE Service (Android) are optional and OFF by default. On iOS, unsigned sideloaded .ipa builds need periodic re-signing with a free Apple ID (typically every 7 days) and pause in the background per iOS rules. Linux currently has no native tray/BLE daemon.',
      ),
      (
        icon: CupertinoIcons.checkmark_alt_circle_fill,
        heading: 'Official Releases & Checksums',
        body: 'Official compiled binaries are published only on github.com/anuraaag23/tapsend/releases with SHA-256 checksums. Verify checksums before installing.',
      ),
      (
        icon: CupertinoIcons.exclamationmark_circle_fill,
        heading: 'Warranty & Liability Disclaimer',
        body: 'Tap Send is provided "as is" without warranties of any kind. To the maximum extent permitted by law, the author is not liable for data loss, transfer interruptions, or indirect damages arising from use of the app.',
      ),
    ];

    showLiquidGlassInfoSheet(
      context: context,
      icon: CupertinoIcons.doc_text_fill,
      accentColor: LiquidGlassTheme.systemCyan,
      title: 'Terms & Conditions',
      subtitle: 'Last updated December 2026',
      bodyBuilder: (_) => Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (int i = 0; i < sections.length; i++) ...[
            if (i > 0) const SizedBox(height: 11),
            Container(
              padding: const EdgeInsets.all(13),
              decoration: BoxDecoration(
                color: isDark
                    ? Colors.white.withValues(alpha: 0.05)
                    : LiquidGlassTheme.obsidianBlack.withValues(alpha: 0.035),
                borderRadius: BorderRadius.circular(18),
                border: Border.all(
                  color: isDark
                      ? Colors.white.withValues(alpha: 0.09)
                      : LiquidGlassTheme.obsidianBlack.withValues(alpha: 0.06),
                ),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(
                    sections[i].icon,
                    size: 18,
                    color: LiquidGlassTheme.semanticInk(context, LiquidGlassTheme.systemCyan),
                  ),
                  const SizedBox(width: 11),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          sections[i].heading,
                          style: TextStyle(
                            fontSize: 13.8,
                            fontWeight: FontWeight.w700,
                            color: ink,
                          ),
                        ),
                        const SizedBox(height: 4),
                        Text(
                          sections[i].body,
                          style: TextStyle(
                            fontSize: 12.5,
                            color: inkMuted,
                            height: 1.44,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ],
          const SizedBox(height: 12),
          Center(
            child: Text(
              '© 2026 Anurag · MIT License (Open Source)',
              style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600, color: accentInk),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildOwnerWatermarkFooter({
    required double glass,
    required bool isDark,
    required Color ink,
    required Color inkMuted,
    required Color accent,
    required Color accentInk,
  }) {
    return RepaintBoundary(
      child: LiquidGlassSurface(
        borderRadius: 22,
        glassStrength: glass * 0.88,
        liveBlur: false,
        accentWetColor: accent,
        padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 18),
        child: Column(
          children: [
            Container(
              width: 44,
              height: 44,
              alignment: Alignment.center,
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
                    padding: const EdgeInsets.all(6.0),
                    child: Image.asset(
                      'assets/images/app_logo.png',
                      fit: BoxFit.contain,
                      filterQuality: FilterQuality.medium,
                    ),
                  ),
                ),
              ),
            ),
          const SizedBox(height: 10),
          Text(
            'Tap Send · v1.0.48',
            style: TextStyle(
              fontSize: 15,
              fontWeight: FontWeight.w800,
              color: ink,
              letterSpacing: -0.2,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            'Open Source · Created by Anurag',
            style: TextStyle(
              fontSize: 12.8,
              fontWeight: FontWeight.w700,
              color: accentInk,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            '© 2026 Anurag · Licensed under the MIT License',
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: 11.8,
              fontWeight: FontWeight.w600,
              color: inkMuted,
            ),
          ),
          const SizedBox(height: 6),
          Text(
            'Zero-Cloud Local P2P Engine · Wi-Fi LAN + Bluetooth LE Mesh',
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: 11,
              color: inkMuted.withValues(alpha: 0.8),
              letterSpacing: 0.2,
            ),
          ),
        ],
      ),
      ),
    );
  }

  Widget _buildInfoRow(String label, String value) {
    final ink = LiquidGlassTheme.ink(context);
    final inkMuted = LiquidGlassTheme.inkMuted(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 5),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Flexible(
            child: Text(label, style: TextStyle(fontSize: 13.5, color: inkMuted)),
          ),
          const SizedBox(width: 12),
          Flexible(
            child: Text(
              value,
              textAlign: TextAlign.right,
              style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700, color: ink),
            ),
          ),
        ],
      ),
    );
  }
}
