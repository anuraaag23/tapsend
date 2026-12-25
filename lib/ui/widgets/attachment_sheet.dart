import 'package:flutter/cupertino.dart';
import '../../theme/ios_animated_icons.dart';
import '../../theme/liquid_glass_surface.dart';
import '../../theme/liquid_glass_theme.dart';
import '../../theme/responsive_layout.dart';

class AttachmentSheet extends StatelessWidget {
  final VoidCallback onPickFile;
  final VoidCallback onPickMedia;
  final VoidCallback? onPickFolder;
  final VoidCallback? onSendClipboard;
  final VoidCallback onStartCall;
  final VoidCallback? onStartVideoCall;

  const AttachmentSheet({
    super.key,
    required this.onPickFile,
    required this.onPickMedia,
    this.onPickFolder,
    this.onSendClipboard,
    required this.onStartCall,
    this.onStartVideoCall,
  });

  @override
  Widget build(BuildContext context) {
    final isDark = LiquidGlassTheme.isDark(context);
    final inkMuted = LiquidGlassTheme.inkMuted(context);
    final maxW = ResponsiveLayout.isWide(context) ? 540.0 : double.infinity;

    return SafeArea(
      child: Center(
        heightFactor: 1.0,
        child: ConstrainedBox(
          constraints: BoxConstraints(maxWidth: maxW),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
            child: LiquidGlassSurface(
              borderRadius: 32.0,
              glassStrength: 0.78,
              liveBlur: false,
              fillOpacity: isDark ? 0.95 : 0.97,
              padding: const EdgeInsets.fromLTRB(16, 14, 16, 18),
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      width: 40,
                      height: 4.5,
                      decoration: BoxDecoration(
                        color: isDark
                            ? LiquidGlassTheme.mintMist.withValues(alpha: 0.25)
                            : LiquidGlassTheme.obsidianPine.withValues(alpha: 0.16),
                        borderRadius: BorderRadius.circular(3),
                      ),
                    ),
                    const SizedBox(height: 18),
                    Wrap(
                      alignment: WrapAlignment.spaceEvenly,
                      spacing: 14,
                      runSpacing: 14,
                      children: [
                        _buildActionTile(
                          context: context,
                          icon: Icon(
                            CupertinoIcons.doc_fill,
                            color: LiquidGlassTheme.semanticInk(context, LiquidGlassTheme.systemBlue),
                            size: 24,
                          ),
                          accent: LiquidGlassTheme.systemBlue,
                          label: 'Send File',
                          onTap: () {
                            final cb = onPickFile;
                            Navigator.pop(context);
                            Future<void>.delayed(
                              const Duration(milliseconds: 120),
                              cb,
                            );
                          },
                        ),
                        _buildActionTile(
                          context: context,
                          icon: Icon(
                            CupertinoIcons.photo_on_rectangle,
                            color: LiquidGlassTheme.semanticInk(context, LiquidGlassTheme.systemOrange),
                            size: 24,
                          ),
                          accent: LiquidGlassTheme.systemOrange,
                          label: 'Gallery',
                          onTap: () {
                            final cb = onPickMedia;
                            Navigator.pop(context);
                            Future<void>.delayed(
                              const Duration(milliseconds: 120),
                              cb,
                            );
                          },
                        ),
                        if (onPickFolder != null)
                          _buildActionTile(
                            context: context,
                            icon: Icon(
                              CupertinoIcons.folder_fill,
                              color: LiquidGlassTheme.semanticInk(context, LiquidGlassTheme.systemCyan),
                              size: 24,
                            ),
                            accent: LiquidGlassTheme.systemCyan,
                            label: 'Folder',
                            onTap: () {
                              final cb = onPickFolder!;
                              Navigator.pop(context);
                              Future<void>.delayed(
                                const Duration(milliseconds: 120),
                                cb,
                              );
                            },
                          ),
                        if (onSendClipboard != null)
                          _buildActionTile(
                            context: context,
                            icon: Icon(
                              CupertinoIcons.doc_on_clipboard_fill,
                              color: LiquidGlassTheme.semanticInk(context, LiquidGlassTheme.primary),
                              size: 23,
                            ),
                            accent: LiquidGlassTheme.primary,
                            label: 'Clipboard',
                            onTap: () {
                              final cb = onSendClipboard!;
                              Navigator.pop(context);
                              Future<void>.delayed(
                                const Duration(milliseconds: 120),
                                cb,
                              );
                            },
                          ),
                        _buildActionTile(
                          context: context,
                          icon: IOSAnimatedIcon(
                            kind: IOSSymbolKind.phone,
                            color: LiquidGlassTheme.semanticInk(context, LiquidGlassTheme.systemGreen),
                            size: 24,
                            active: true,
                            isDark: isDark,
                          ),
                          accent: LiquidGlassTheme.systemGreen,
                          label: 'Voice Call',
                          onTap: () {
                            Navigator.pop(context);
                            onStartCall();
                          },
                        ),
                        if (onStartVideoCall != null)
                          _buildActionTile(
                            context: context,
                            icon: IOSAnimatedIcon(
                              kind: IOSSymbolKind.video,
                              color: LiquidGlassTheme.semanticInk(context, LiquidGlassTheme.systemViolet),
                              size: 24,
                              active: true,
                              isDark: isDark,
                            ),
                            accent: LiquidGlassTheme.systemViolet,
                            label: 'Video Call',
                            onTap: () {
                              Navigator.pop(context);
                              onStartVideoCall!();
                            },
                          ),
                      ],
                    ),
                    const SizedBox(height: 16),
                    LiquidGlassTapButton(
                      onTap: () => Navigator.pop(context),
                      width: double.infinity,
                      height: 46,
                      borderRadius: 23,
                      child: Text(
                        'Cancel',
                        style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700, color: inkMuted),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildActionTile({
    required BuildContext context,
    required Widget icon,
    required Color accent,
    required String label,
    required VoidCallback onTap,
  }) {
    final isDark = LiquidGlassTheme.isDark(context);
    return LiquidGlassTapButton(
      onTap: onTap,
      width: 82,
      height: 82,
      borderRadius: 24,
      tintColor: accent.withValues(alpha: isDark ? 0.22 : 0.14),
      accentWetColor: accent,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        mainAxisAlignment: MainAxisAlignment.center,
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          icon,
          const SizedBox(height: 6),
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w700,
                color: LiquidGlassTheme.ink(context),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
