import 'dart:io';
import 'package:desktop_drop/desktop_drop.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/services.dart';
import '../../models/peer_device.dart';
import '../../theme/liquid_glass_surface.dart';
import '../../theme/liquid_glass_theme.dart';
import '../../theme/rubber_elastic.dart';

class DeviceTile extends StatefulWidget {
  final PeerDevice peer;
  final VoidCallback onChat;
  final VoidCallback? onCall;
  final void Function(File file, String fileName)? onFileDropped;
  final String? lastMessageText;
  final String? lastMessageTime;
  final int unreadCount;
  final bool isFile;
  final bool isSelected;
  final bool isWifiReachable;
  final VoidCallback? onLongPress;

  const DeviceTile({
    super.key,
    required this.peer,
    required this.onChat,
    this.onCall,
    this.onFileDropped,
    this.lastMessageText,
    this.lastMessageTime,
    this.unreadCount = 0,
    this.isFile = false,
    this.isSelected = false,
    this.isWifiReachable = false,
    this.onLongPress,
  });

  @override
  State<DeviceTile> createState() => _DeviceTileState();
}

class _DeviceTileState extends State<DeviceTile> {
  bool _isDraggingOver = false;

  @override
  Widget build(BuildContext context) {
    final isDark = LiquidGlassTheme.isDark(context);
    final ink = LiquidGlassTheme.ink(context);
    final inkMuted = LiquidGlassTheme.inkMuted(context);
    final accentInk = LiquidGlassTheme.accentInk(context);
    final accent = LiquidGlassTheme.primary;
    final isDesktop = Platform.isWindows || Platform.isMacOS || Platform.isLinux;

    final Color statusColor = !widget.peer.hasApp
        ? LiquidGlassTheme.systemOrange
        : (widget.peer.isWifiOnline
            ? LiquidGlassTheme.systemGreen
            : (widget.isWifiReachable
                ? LiquidGlassTheme.systemOrange
                : (widget.peer.isBleOnline
                    ? LiquidGlassTheme.systemCyan
                    : (isDark
                        ? const Color(0x66FFFFFF)
                        : const Color(0xFF9AA5A0)))));

    final String addressChipText;
    if (widget.peer.ip.isNotEmpty) {
      addressChipText = widget.peer.ip.split(':').first;
    } else if (widget.peer.isBleOnline) {
      addressChipText = widget.peer.rssi != null ? 'BLE ${widget.peer.rssi}dBm' : 'BLE Mesh';
    } else {
      addressChipText = 'No IP';
    }

    Widget cardBody = Padding(
      padding: const EdgeInsets.symmetric(horizontal: 9.0, vertical: 4.5),
      child: GestureDetector(
        behavior: HitTestBehavior.translucent,
        onSecondaryTap: isDesktop && widget.onLongPress != null
            ? () => widget.onLongPress?.call()
            : null,
        child: RubberElasticTap(
        pressedScale: 0.96,
        rubberSquashRatio: 0.25,
        borderRadius: BorderRadius.circular(22.0),
        semanticLabel: widget.peer.name,
        onTap: () {
          HapticFeedback.selectionClick();
          widget.onChat();
        },
        onLongPress: widget.onLongPress,
        child: LiquidGlassSurface(
          borderRadius: 22.0,
          glassStrength: 0.60,
          liveBlur: false,
          interactive: (_isDraggingOver || widget.isSelected) ? 0.65 : 0.0,
          tintColor: _isDraggingOver
              ? accent.withValues(alpha: 0.25)
              : (widget.isSelected
                  ? accent.withValues(alpha: isDark ? 0.22 : 0.14)
                  : null),
          accentWetColor: _isDraggingOver || widget.isSelected ? accent : null,
          padding: const EdgeInsets.symmetric(horizontal: 10.0, vertical: 10.0),
          child: Row(
            children: [
              // Luminous Avatar + Live Link Dot
              Stack(
                children: [
                  Container(
                    width: 48,
                    height: 48,
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.topLeft,
                        end: Alignment.bottomRight,
                        colors: [
                          accent.withValues(alpha: isDark ? 0.28 : 0.18),
                          accent.withValues(alpha: isDark ? 0.12 : 0.08),
                        ],
                      ),
                      shape: BoxShape.circle,
                      border: Border.all(
                        color: LiquidGlassTheme.mintMist.withValues(alpha: isDark ? 0.18 : 0.65),
                        width: 1.0,
                      ),
                    ),
                    child: Center(
                      child: Icon(
                        widget.peer.platformIcon,
                        size: 22,
                        color: accentInk,
                      ),
                    ),
                  ),
                  Positioned(
                    bottom: 0,
                    right: 0,
                    child: Container(
                      width: 13.5,
                      height: 13.5,
                      decoration: BoxDecoration(
                        color: statusColor,
                        shape: BoxShape.circle,
                        border: Border.all(
                          color: isDark ? LiquidGlassTheme.surfaceDark : LiquidGlassTheme.mintMist,
                          width: 2.0,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(width: 12.0),

              // Device Details & Last Message
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Row(
                      children: [
                        Flexible(
                          child: Text(
                            widget.peer.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 15.5,
                              fontWeight: FontWeight.w700,
                              color: ink,
                              letterSpacing: -0.2,
                            ),
                          ),
                        ),
                        if (!widget.peer.hasApp) ...[
                          const SizedBox(width: 6.0),
                          _buildChip(
                            isDark: isDark,
                            icon: CupertinoIcons.wifi,
                            label: 'Wi-Fi',
                            color: inkMuted,
                          ),
                        ] else if (widget.peer.isWifiOnline && widget.peer.isBleOnline) ...[
                          const SizedBox(width: 6.0),
                          _buildChip(
                            isDark: isDark,
                            icon: CupertinoIcons.arrow_branch,
                            label: 'Hybrid',
                            color: LiquidGlassTheme.semanticInk(context, LiquidGlassTheme.systemGreen),
                          ),
                        ] else if (widget.peer.isWifiOnline) ...[
                          const SizedBox(width: 6.0),
                          _buildChip(
                            isDark: isDark,
                            icon: CupertinoIcons.wifi,
                            label: 'Online',
                            color: LiquidGlassTheme.semanticInk(context, LiquidGlassTheme.systemGreen),
                          ),
                        ] else if (widget.isWifiReachable) ...[
                          const SizedBox(width: 6.0),
                          _buildChip(
                            isDark: isDark,
                            icon: CupertinoIcons.wifi,
                            label: 'Standby',
                            color: LiquidGlassTheme.semanticInk(context, LiquidGlassTheme.systemOrange),
                          ),
                        ] else if (widget.peer.isBleOnline) ...[
                          const SizedBox(width: 6.0),
                          _buildChip(
                            isDark: isDark,
                            icon: CupertinoIcons.bluetooth,
                            label: 'BLE',
                            color: LiquidGlassTheme.semanticInk(context, LiquidGlassTheme.systemCyan),
                          ),
                        ] else ...[
                          const SizedBox(width: 6.0),
                          _buildChip(
                            isDark: isDark,
                            icon: CupertinoIcons.wifi_slash,
                            label: 'Offline',
                            color: inkMuted,
                          ),
                        ],
                      ],
                    ),
                    const SizedBox(height: 4.0),
                    Row(
                      children: [
                        Flexible(
                          fit: FlexFit.loose,
                          child: ConstrainedBox(
                            constraints: const BoxConstraints(maxWidth: 112),
                            child: Container(
                              padding: const EdgeInsets.symmetric(horizontal: 5.0, vertical: 2.0),
                              decoration: BoxDecoration(
                                color: isDark
                                    ? LiquidGlassTheme.mintMist.withValues(alpha: 0.08)
                                    : LiquidGlassTheme.obsidianPine.withValues(alpha: 0.06),
                                borderRadius: BorderRadius.circular(6.0),
                              ),
                              child: Text(
                                addressChipText,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 10.0,
                                  fontFamily: 'monospace',
                                  fontWeight: FontWeight.w600,
                                  color: inkMuted,
                                ),
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(width: 5.0),
                        if (!widget.peer.hasApp)
                          Expanded(
                            child: Text(
                              widget.lastMessageText ?? 'Wi-Fi Device · Tap to inspect',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 12.0,
                                color: inkMuted,
                                fontWeight: FontWeight.w500,
                              ),
                            ),
                          )
                        else if (_isDraggingOver)
                          Expanded(
                            child: Text(
                              'Drop file here to send',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 12.0,
                                fontWeight: FontWeight.w700,
                                color: accentInk,
                              ),
                            ),
                          )
                        else if (widget.lastMessageText != null) ...[
                          if (widget.isFile) ...[
                            Icon(CupertinoIcons.paperclip, size: 11, color: inkMuted),
                            const SizedBox(width: 3),
                          ],
                          Expanded(
                            child: Text(
                              widget.lastMessageText!,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 12.2,
                                color: widget.unreadCount > 0 ? ink : inkMuted,
                                fontWeight: widget.unreadCount > 0 ? FontWeight.w600 : FontWeight.w400,
                              ),
                            ),
                          ),
                        ] else
                          Expanded(
                            child: Text(
                              'Tap to message or transfer',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontSize: 12.0, color: inkMuted),
                            ),
                          ),
                      ],
                    ),
                  ],
                ),
              ),

              const SizedBox(width: 8.0),

              // Right Side: Timestamp and Unread Pill
              ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 72),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (widget.lastMessageTime != null) ...[
                      Text(
                        widget.lastMessageTime!,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 10.5,
                          color: widget.unreadCount > 0 ? accentInk : inkMuted,
                          fontWeight: widget.unreadCount > 0 ? FontWeight.w700 : FontWeight.w500,
                        ),
                      ),
                      const SizedBox(height: 4.0),
                    ],
                  if (widget.unreadCount > 0)
                    Container(
                      constraints: const BoxConstraints(minWidth: 20, minHeight: 20),
                      padding: const EdgeInsets.symmetric(horizontal: 6.5, vertical: 2.0),
                      decoration: BoxDecoration(
                        gradient: LiquidGlassTheme.primaryGradient(),
                        borderRadius: BorderRadius.circular(10.0),
                        boxShadow: [
                          BoxShadow(
                            color: accent.withValues(alpha: 0.38),
                            blurRadius: 6,
                            offset: const Offset(0, 2),
                          ),
                        ],
                      ),
                      child: Center(
                        widthFactor: 1.0,
                        heightFactor: 1.0,
                        child: Text(
                          '${widget.unreadCount}',
                          style: const TextStyle(
                            color: Color(0xFFFFFFFF),
                            fontSize: 10.5,
                            fontWeight: FontWeight.w800,
                          ),
                        ),
                      ),
                    )
                    else
                      Icon(
                        CupertinoIcons.chevron_right,
                        size: 13.5,
                        color: widget.isSelected ? accentInk : inkMuted.withValues(alpha: 0.55),
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
      ),
    );

    if (isDesktop && widget.onFileDropped != null) {
      cardBody = DropTarget(
        onDragEntered: (_) => setState(() => _isDraggingOver = true),
        onDragExited: (_) => setState(() => _isDraggingOver = false),
        onDragDone: (details) async {
          setState(() => _isDraggingOver = false);
          for (final item in details.files) {
            if (item.path.isNotEmpty) {
              final file = File(item.path);
              if (await file.exists()) {
                widget.onFileDropped?.call(file, item.name);
              }
            }
          }
        },
        child: cardBody,
      );
    }

    return RepaintBoundary(child: cardBody);
  }

  Widget _buildChip({
    required bool isDark,
    required IconData icon,
    required String label,
    required Color color,
  }) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6.0, vertical: 2.0),
      decoration: BoxDecoration(
        color: color.withValues(alpha: isDark ? 0.18 : 0.12),
        borderRadius: BorderRadius.circular(7.0),
        border: Border.all(color: color.withValues(alpha: isDark ? 0.35 : 0.25)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 10, color: color),
          const SizedBox(width: 3),
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 9.5, fontWeight: FontWeight.w700, color: color),
            ),
          ),
        ],
      ),
    );
  }
}
