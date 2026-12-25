import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import '../../models/chat_message.dart';
import '../../services/local_server.dart';
import '../../theme/ios_animated_icons.dart';
import '../../theme/liquid_glass_surface.dart';
import '../../theme/liquid_glass_theme.dart';

class FileRequestDialog extends StatelessWidget {
  final FileTransferRequest request;
  final VoidCallback onAccepted;
  final VoidCallback? onAcceptAndTrust;
  final VoidCallback onDeclined;

  const FileRequestDialog({
    super.key,
    required this.request,
    required this.onAccepted,
    this.onAcceptAndTrust,
    required this.onDeclined,
  });

  @override
  Widget build(BuildContext context) {
    final isDark = LiquidGlassTheme.isDark(context);
    final ink = LiquidGlassTheme.ink(context);
    final inkMuted = LiquidGlassTheme.inkMuted(context);
    final accent = LiquidGlassTheme.primary;
    final sizeStr = request.fileSize > 0 ? ChatMessage.formatBytes(request.fileSize) : 'Unknown size';

    return Dialog(
      backgroundColor: Colors.transparent,
      elevation: 0,
      insetPadding: const EdgeInsets.symmetric(horizontal: 22, vertical: 24),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 420),
        child: LiquidGlassSurface(
          borderRadius: 30,
          glassStrength: 0.78,
          liveBlur: false,
          accentWetColor: accent,
          padding: const EdgeInsets.fromLTRB(22, 24, 22, 20),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
              Container(
                width: 66,
                height: 66,
                decoration: BoxDecoration(
                  gradient: LiquidGlassTheme.primaryGradient(),
                  borderRadius: BorderRadius.circular(22),
                  boxShadow: [
                    BoxShadow(
                      color: accent.withValues(alpha: 0.35),
                      blurRadius: 16,
                      offset: const Offset(0, 5),
                    ),
                  ],
                ),
                child: const Center(
                  child: IOSAnimatedIcon(
                    kind: IOSSymbolKind.transfer,
                    color: LiquidGlassTheme.mintMist,
                    size: 32,
                    active: true,
                    isDark: true,
                  ),
                ),
              ),
              const SizedBox(height: 16),
              Text(
                'Incoming File Transfer',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 18.5, fontWeight: FontWeight.w800, color: ink),
              ),
              const SizedBox(height: 6),
              Text(
                '${request.senderName} wants to send you:',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 13.5, color: inkMuted),
              ),
              const SizedBox(height: 14),
              LiquidGlassSurface(
                borderRadius: 18,
                glassStrength: 0.52,
                liveBlur: false,
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                child: Row(
                  children: [
                    Icon(CupertinoIcons.doc_fill, color: LiquidGlassTheme.accentInk(context), size: 22),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            request.fileName,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700, color: ink),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            request.relativePath != null && request.relativePath!.contains('/')
                                ? '$sizeStr · ${request.relativePath}'
                                : '$sizeStr · 30-min resume · SHA-256 check',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: 11.5, color: inkMuted),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 20),
              Row(
                children: [
                  Expanded(
                    child: LiquidGlassTapButton(
                      onTap: onDeclined,
                      height: 48,
                      borderRadius: 24,
                      tintColor: LiquidGlassTheme.systemRed.withValues(alpha: isDark ? 0.18 : 0.10),
                      accentWetColor: LiquidGlassTheme.systemRed,
                      child: Text(
                        'Decline',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 14.5,
                          fontWeight: FontWeight.w700,
                          color: LiquidGlassTheme.alertSurface(context),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: LiquidGlassProminentButton(
                      onTap: onAccepted,
                      height: 48,
                      borderRadius: 24,
                      gradient: LiquidGlassTheme.acceptGradient,
                      glowColor: LiquidGlassTheme.systemGreen,
                      child: const Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(CupertinoIcons.arrow_down_circle_fill, size: 17, color: Colors.white),
                          SizedBox(width: 6),
                          Flexible(
                            child: Text(
                              'Accept',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.w800, color: Colors.white),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
              if (onAcceptAndTrust != null) ...[
                const SizedBox(height: 10),
                LiquidGlassTapButton(
                  onTap: onAcceptAndTrust!,
                  width: double.infinity,
                  height: 40,
                  borderRadius: 20,
                  tintColor: LiquidGlassTheme.systemBlue.withValues(alpha: isDark ? 0.18 : 0.11),
                  accentWetColor: LiquidGlassTheme.systemBlue,
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        CupertinoIcons.checkmark_shield_fill,
                        size: 15,
                        color: LiquidGlassTheme.semanticInk(context, LiquidGlassTheme.systemBlue),
                      ),
                      const SizedBox(width: 6),
                      Flexible(
                        child: Text(
                          'Accept & Trust ${request.senderName}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w700,
                            color: LiquidGlassTheme.semanticInk(context, LiquidGlassTheme.systemBlue),
                          ),
                        ),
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
    );
  }
}
