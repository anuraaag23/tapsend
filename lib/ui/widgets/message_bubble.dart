import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'package:flutter/cupertino.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:intl/intl.dart';
import 'package:open_filex/open_filex.dart';
import '../../models/chat_message.dart';
import '../../services/native_audio_service.dart';
import '../../services/transfer_service.dart';
import '../../theme/liquid_glass_surface.dart';
import '../../theme/liquid_glass_theme.dart';
import '../../theme/rubber_elastic.dart';
import 'liquid_glass_toast_overlay.dart';

class MessageBubble extends StatefulWidget {
  final ChatMessage message;
  final VoidCallback? onLongPress;
  final VoidCallback? onRetry;
  final void Function(ChatMessage message)? onCancelTransfer;
  final void Function(ChatMessage message)? onCancelTransferAnyway;
  final void Function(ChatMessage message)? onRetryTransfer;
  final bool isPriority;
  final bool isQueuedBehindPriority;
  final bool showPriorityControl;
  final void Function(ChatMessage message)? onTogglePriority;
  final void Function(ChatMessage message)? onReply;
  final void Function(String messageId)? onTapReplyQuote;
  final bool isHighlighted;
  final String? currentUserName;

  const MessageBubble({
    super.key,
    required this.message,
    this.onLongPress,
    this.onRetry,
    this.onCancelTransfer,
    this.onCancelTransferAnyway,
    this.onRetryTransfer,
    this.isPriority = false,
    this.isQueuedBehindPriority = false,
    this.showPriorityControl = false,
    this.onTogglePriority,
    this.onReply,
    this.onTapReplyQuote,
    this.isHighlighted = false,
    this.currentUserName,
  });

  @override
  State<MessageBubble> createState() => _MessageBubbleState();
}

/// Single shared 1-second clock shared across all mounted failed/cancelled file bubbles
/// so cancelling 15+ files runs 1 timer instead of 15 separate periodic timers.
class _SharedCountdownClock {
  static Timer? _timer;
  static final Set<VoidCallback> _listeners = <VoidCallback>{};

  static void attach(VoidCallback listener) {
    if (_listeners.add(listener) && _timer == null) {
      _timer = Timer.periodic(const Duration(seconds: 1), (_) {
        for (final cb in List<VoidCallback>.from(_listeners)) {
          cb();
        }
      });
    }
  }

  static void detach(VoidCallback listener) {
    _listeners.remove(listener);
    if (_listeners.isEmpty) {
      _timer?.cancel();
      _timer = null;
    }
  }
}

class _MessageBubbleState extends State<MessageBubble>
    with WidgetsBindingObserver {
  bool _countdownAttached = false;
  DateTime? _countdownStoppedAt;
  String? _checkedFilePath;
  bool _hasLocalFile = false;
  bool _checkedOnce = false;
  final List<TapGestureRecognizer> _linkRecognizers = [];
  String? _cachedLinkContent;
  List<({int start, int end, String url})> _cachedLinks = const [];
  bool _isAppPaused = false;
  double _replyDragOffset = 0.0;
  bool _replyHapticFired = false;

  static const double _replyTriggerDistance = 44.0;
  static const double _replyMaxDrag = 68.0;
  static final DateFormat _timeFmt = DateFormat('hh:mm a');

  void _disposeLinkRecognizers() {
    for (final rec in _linkRecognizers) {
      rec.dispose();
    }
    _linkRecognizers.clear();
  }

  void _copyLink(String url) {
    HapticFeedback.lightImpact();
    Clipboard.setData(ClipboardData(text: url));
    final preview = url.length > 52 ? '${url.substring(0, 52)}…' : url;
    LiquidGlassToastController.instance.showSuccess(
      'Link Copied',
      subtitle: preview,
    );
  }

  String _formatReplySender(String? rawSender) {
    final trimmed = rawSender?.trim() ?? '';
    if (trimmed.isEmpty) return 'Message';
    final me = widget.currentUserName?.trim() ?? '';
    if (me.isNotEmpty && trimmed.toLowerCase() == me.toLowerCase()) {
      return 'You';
    }
    return trimmed;
  }

  Widget _buildRichTextContent(
    BuildContext context, {
    required String content,
    required bool isMe,
    required bool isBle,
    required TextStyle baseStyle,
  }) {
    if (widget.message.isDeleted) {
      if (_cachedLinkContent != null) {
        _disposeLinkRecognizers();
        _cachedLinkContent = null;
        _cachedLinks = const [];
      }
      return Text(content, style: baseStyle);
    }

    if (_cachedLinkContent != content) {
      _disposeLinkRecognizers();
      _cachedLinkContent = content;
      _cachedLinks = ChatMessage.findLinks(content);
      for (final link in _cachedLinks) {
        final url = link.url;
        _linkRecognizers.add(TapGestureRecognizer()..onTap = () => _copyLink(url));
      }
    }
    if (_cachedLinks.isEmpty) {
      return Text(content, style: baseStyle);
    }

    final isDark = LiquidGlassTheme.isDark(context);
    final linkColor = isMe
        ? (isBle ? const Color(0xFFD2F5FF) : const Color(0xFFC5FCEF))
        : (isDark ? const Color(0xFF7AD2F5) : const Color(0xFF0A66C2));
    final linkStyle = baseStyle.copyWith(
      color: linkColor,
      decoration: TextDecoration.underline,
      decorationColor: linkColor.withValues(alpha: 0.82),
      fontWeight: FontWeight.w600,
    );

    final spans = <InlineSpan>[];
    var cursor = 0;
    for (var i = 0; i < _cachedLinks.length; i++) {
      final link = _cachedLinks[i];
      if (link.start > cursor) {
        spans.add(TextSpan(text: content.substring(cursor, link.start)));
      }
      spans.add(TextSpan(
        text: link.url,
        style: linkStyle,
        recognizer: _linkRecognizers[i],
      ));
      cursor = link.end;
    }
    if (cursor < content.length) {
      spans.add(TextSpan(text: content.substring(cursor)));
    }
    return Text.rich(TextSpan(style: baseStyle, children: spans));
  }

  Widget _buildReplyQuote(BuildContext context, {required bool isMe, required bool isBle}) {
    final replyId = widget.message.replyToMessageId;
    final replyText = widget.message.replyToContent;
    if (replyId == null || replyText == null || replyText.isEmpty || widget.message.isDeleted) {
      return const SizedBox.shrink();
    }
    final isDark = LiquidGlassTheme.isDark(context);
    final barColor = isMe
        ? (isBle ? const Color(0xFF9EE3FA) : const Color(0xFF9AF2D4))
        : (isBle ? LiquidGlassTheme.systemCyan : LiquidGlassTheme.primary);
    final quoteBg = isMe
        ? Colors.black.withValues(alpha: 0.16)
        : (isDark ? Colors.white.withValues(alpha: 0.08) : Colors.black.withValues(alpha: 0.05));
    final nameColor = isMe
        ? barColor
        : LiquidGlassTheme.accentInk(context);
    final previewColor = isMe
        ? Colors.white.withValues(alpha: 0.86)
        : LiquidGlassTheme.inkSecondary(context);
    final isFileQuote = widget.message.replyToType == 'file';

    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: widget.onTapReplyQuote != null ? () => widget.onTapReplyQuote!(replyId) : null,
      child: Container(
        margin: const EdgeInsets.only(bottom: 6.0),
        padding: const EdgeInsets.fromLTRB(9.0, 6.0, 10.0, 6.0),
        decoration: BoxDecoration(
          color: quoteBg,
          borderRadius: BorderRadius.circular(11.0),
          border: Border(
            left: BorderSide(color: barColor, width: 3.0),
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              _formatReplySender(widget.message.replyToSenderName),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w800,
                color: nameColor,
              ),
            ),
            const SizedBox(height: 1.5),
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (isFileQuote) ...[
                  Icon(CupertinoIcons.doc_fill, size: 11.5, color: previewColor),
                  const SizedBox(width: 4.0),
                ],
                Flexible(
                  child: Text(
                    replyText,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12.0,
                      color: previewColor,
                      height: 1.25,
                    ),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _checkAndStartTimer();
    _refreshLocalFileExists();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _isAppPaused = false;
      _checkAndStartTimer();
      _refreshLocalFileExists();
    } else if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden) {
      _isAppPaused = true;
      _detachCountdown();
    }
  }

  @override
  void didUpdateWidget(covariant MessageBubble oldWidget) {
    super.didUpdateWidget(oldWidget);
    _checkAndStartTimer();
    if (oldWidget.message.filePath != widget.message.filePath ||
        oldWidget.message.status != widget.message.status) {
      _refreshLocalFileExists();
    }
  }

  Future<void> _refreshLocalFileExists() async {
    final path = widget.message.filePath;
    if (path == null || path.isEmpty) {
      _checkedFilePath = null;
      _checkedOnce = true;
      if (_hasLocalFile && mounted) {
        setState(() {
          _hasLocalFile = false;
        });
      }
      return;
    }
    _checkedFilePath = path;
    final exists = (Platform.isAndroid && TransferService.isContentUri(path))
        ? await NativeAudioService.checkContentUriExists(path)
        : await File(path).exists();
    if (mounted && _checkedFilePath == path && (_hasLocalFile != exists || !_checkedOnce)) {
      setState(() {
        _hasLocalFile = exists;
        _checkedOnce = true;
      });
    }
  }

  Future<void> _openCompletedFile() async {
    final path = widget.message.filePath;
    if (path == null || path.isEmpty) {
      LiquidGlassToastController.instance.showError(
        'File Not Found',
        subtitle: 'File not found or deleted from the device.',
      );
      return;
    }
    if (Platform.isAndroid && TransferService.isContentUri(path)) {
      final opened = await NativeAudioService.openContentUri(path);
      if (!opened) {
        if (mounted) {
          setState(() {
            _hasLocalFile = false;
            _checkedOnce = true;
          });
        }
        LiquidGlassToastController.instance.showError(
          'File Not Found',
          subtitle: 'File not found or permission expired on the device.',
        );
      }
      return;
    }
    final exists = await File(path).exists();
    if (!exists) {
      if (mounted) {
        setState(() {
          _hasLocalFile = false;
          _checkedOnce = true;
        });
      }
      LiquidGlassToastController.instance.showError(
        'File Not Found',
        subtitle: 'File not found or deleted from the device.',
      );
      return;
    }
    try {
      final result = await OpenFilex.open(path);
      final stillExists = await File(path).exists();
      if (result.type == ResultType.fileNotFound || !stillExists) {
        if (mounted) {
          setState(() {
            _hasLocalFile = false;
            _checkedOnce = true;
          });
        }
        LiquidGlassToastController.instance.showError(
          'File Not Found',
          subtitle: 'File not found or deleted from the device.',
        );
      } else if (result.type != ResultType.done &&
          result.type != ResultType.noAppToOpen) {
        LiquidGlassToastController.instance.showInfo(
          'Unable to Open File',
          subtitle: result.message.isNotEmpty
              ? result.message
              : 'File may have been moved or removed.',
        );
      }
    } catch (_) {
      LiquidGlassToastController.instance.showError(
        'File Not Found',
        subtitle: 'File not found or deleted from the device.',
      );
    }
  }

  void _onCountdownTick() {
    if (!mounted || _countdownStoppedAt == null) {
      _detachCountdown();
      return;
    }
    if (DateTime.now().difference(_countdownStoppedAt!).inMinutes >= 30) {
      _detachCountdown();
    }
    setState(() {});
  }

  void _detachCountdown() {
    if (_countdownAttached) {
      _countdownAttached = false;
      _SharedCountdownClock.detach(_onCountdownTick);
    }
    _countdownStoppedAt = null;
  }

  void _checkAndStartTimer() {
    if (_isAppPaused) return;
    final isFailed = widget.message.status == MessageStatus.failed ||
        widget.message.status == MessageStatus.cancelled;
    if (isFailed && widget.message.type == MessageType.file && !widget.message.cacheCleared) {
      final stoppedAt = widget.message.transferStoppedAt ?? widget.message.timestamp;
      final elapsed = DateTime.now().difference(stoppedAt);
      if (elapsed.inMinutes < 30) {
        _countdownStoppedAt = stoppedAt;
        if (!_countdownAttached) {
          _countdownAttached = true;
          _SharedCountdownClock.attach(_onCountdownTick);
        }
        return;
      }
    }
    _detachCountdown();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _detachCountdown();
    _disposeLinkRecognizers();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (widget.message.type == MessageType.call) {
      return RepaintBoundary(child: _buildCallLogItem(context));
    }

    final isDark = LiquidGlassTheme.isDark(context);
    final isMe = widget.message.isMe;
    final isBle = widget.message.transport == 'bluetooth';
    final timeStr = _timeFmt.format(widget.message.timestamp);
    final accent = isBle ? LiquidGlassTheme.systemCyan : LiquidGlassTheme.primary;

    final Color bubbleColor;
    final Color textColor;
    final Color timeColor;

    if (isMe) {
      bubbleColor = isBle
          ? (isDark ? const Color(0xFF1A4A63) : const Color(0xFF216182))
          : (isDark
              ? LiquidGlassTheme.primaryDark.withValues(alpha: 0.92)
              : Color.lerp(accent, LiquidGlassTheme.primaryDark, 0.35)!);
      textColor = const Color(0xFFFFFFFF);
      timeColor = const Color(0xFFFFFFFF).withValues(alpha: 0.84);
    } else {
      bubbleColor = isDark
          ? LiquidGlassTheme.elevatedObsidian.withValues(alpha: 0.96)
          : const Color(0xFFFFFFFF);
      textColor = LiquidGlassTheme.ink(context);
      timeColor = LiquidGlassTheme.inkMuted(context);
    }

    final isFileCard =
        widget.message.type == MessageType.file && !widget.message.isDeleted;

    return LayoutBuilder(
      builder: (context, constraints) {
        final availW = constraints.hasBoundedWidth && constraints.maxWidth.isFinite
            ? constraints.maxWidth
            : MediaQuery.sizeOf(context).width;
        final maxW = (availW * 0.82).clamp(180.0, 560.0);

        final canSwipeReply = widget.onReply != null && !widget.message.isDeleted;
        final swipeFraction = (_replyDragOffset / _replyTriggerDistance).clamp(0.0, 1.0);
        final highlightBg = widget.isHighlighted
            ? (isBle ? LiquidGlassTheme.systemCyan : LiquidGlassTheme.primary)
                .withValues(alpha: isDark ? 0.22 : 0.14)
            : Colors.transparent;

        final bubbleContent = Container(
          margin: const EdgeInsets.symmetric(horizontal: 12.0, vertical: 3.5),
          constraints: BoxConstraints(maxWidth: maxW),
          decoration: BoxDecoration(
            color: isFileCard ? Colors.transparent : bubbleColor,
            borderRadius: BorderRadius.only(
              topLeft: const Radius.circular(20.0),
              topRight: const Radius.circular(20.0),
              bottomLeft: Radius.circular(isMe ? 20.0 : 6.0),
              bottomRight: Radius.circular(isMe ? 6.0 : 20.0),
            ),
            border: isFileCard
                ? null
                : Border.all(
                    color: isMe
                        ? LiquidGlassTheme.mintMist.withValues(alpha: 0.25)
                        : (isDark
                            ? LiquidGlassTheme.mintMist.withValues(alpha: 0.14)
                            : LiquidGlassTheme.obsidianPine.withValues(alpha: 0.08)),
                    width: 0.8,
                  ),
            boxShadow: isFileCard
                ? null
                : [
                    BoxShadow(
                      color: (isMe ? accent : LiquidGlassTheme.obsidianPine)
                          .withValues(alpha: isDark ? 0.28 : (isMe ? 0.18 : 0.08)),
                      blurRadius: 10.0,
                      offset: const Offset(0, 3),
                    ),
                  ],
          ),
          padding: isFileCard
              ? EdgeInsets.zero
              : const EdgeInsets.symmetric(horizontal: 13.0, vertical: 9.0),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.end,
            mainAxisSize: MainAxisSize.min,
            children: [
              if (!isFileCard &&
                  widget.message.replyToMessageId != null &&
                  widget.message.replyToContent != null &&
                  !widget.message.isDeleted)
                Align(
                  alignment: Alignment.centerLeft,
                  child: _buildReplyQuote(context, isMe: isMe, isBle: isBle),
                ),
              if (isFileCard)
                _buildFileCard(context, maxCardWidth: math.min(330.0, maxW - 12.0))
              else
                Align(
                  alignment: Alignment.centerLeft,
                  child: _buildRichTextContent(
                    context,
                    content: widget.message.content,
                    isMe: isMe,
                    isBle: isBle,
                    baseStyle: TextStyle(
                      fontSize: 15.0,
                      color: widget.message.isDeleted
                          ? (isMe
                              ? LiquidGlassTheme.mintMist.withValues(alpha: 0.78)
                              : LiquidGlassTheme.inkMuted(context))
                          : textColor,
                      fontStyle: widget.message.isDeleted
                          ? FontStyle.italic
                          : FontStyle.normal,
                      height: 1.36,
                      fontWeight: FontWeight.w400,
                    ),
                  ),
                ),
              const SizedBox(height: 3.0),
              Padding(
                padding: isFileCard
                    ? const EdgeInsets.symmetric(horizontal: 6)
                    : EdgeInsets.zero,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (isBle) ...[
                      Icon(
                        CupertinoIcons.bluetooth,
                        size: 10.5,
                        color: isMe
                            ? LiquidGlassTheme.mintMist.withValues(alpha: 0.85)
                            : LiquidGlassTheme.systemCyan,
                      ),
                      const SizedBox(width: 3),
                    ],
                    Text(
                      timeStr,
                      style: TextStyle(
                        fontSize: 10.5,
                        color: isFileCard
                            ? LiquidGlassTheme.inkMuted(context)
                            : timeColor,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                    if (isMe) ...[
                      const SizedBox(width: 4.0),
                      _buildStatusIcon(context, isFileCard: isFileCard),
                    ],
                  ],
                ),
              ),
            ],
          ),
        );

        return RepaintBoundary(
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 240),
            color: highlightBg,
            child: GestureDetector(
              behavior: HitTestBehavior.translucent,
              onHorizontalDragUpdate: canSwipeReply
                  ? (details) {
                      final next = (_replyDragOffset + details.delta.dx * 0.85)
                          .clamp(0.0, _replyMaxDrag);
                      if (next >= _replyTriggerDistance && !_replyHapticFired) {
                        _replyHapticFired = true;
                        HapticFeedback.lightImpact();
                      } else if (next < _replyTriggerDistance * 0.85) {
                        _replyHapticFired = false;
                      }
                      if (next != _replyDragOffset) {
                        setState(() => _replyDragOffset = next);
                      }
                    }
                  : null,
              onHorizontalDragEnd: canSwipeReply
                  ? (_) {
                      final shouldReply = _replyDragOffset >= _replyTriggerDistance;
                      setState(() {
                        _replyDragOffset = 0.0;
                        _replyHapticFired = false;
                      });
                      if (shouldReply) {
                        widget.onReply?.call(widget.message);
                      }
                    }
                  : null,
              onHorizontalDragCancel: canSwipeReply
                  ? () {
                      setState(() {
                        _replyDragOffset = 0.0;
                        _replyHapticFired = false;
                      });
                    }
                  : null,
              child: Stack(
                alignment: Alignment.centerLeft,
                children: [
                  if (canSwipeReply && _replyDragOffset > 2.0)
                    Positioned(
                      left: 14.0,
                      child: Opacity(
                        opacity: swipeFraction,
                        child: Transform.scale(
                          scale: 0.6 + 0.4 * swipeFraction,
                          child: Container(
                            width: 30.0,
                            height: 30.0,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              color: (swipeFraction >= 1.0
                                      ? accent
                                      : (isDark ? Colors.white24 : Colors.black12))
                                  .withValues(alpha: swipeFraction >= 1.0 ? 0.92 : 0.65),
                            ),
                            child: Icon(
                              CupertinoIcons.reply,
                              size: 15.0,
                              color: swipeFraction >= 1.0
                                  ? Colors.white
                                  : LiquidGlassTheme.ink(context),
                            ),
                          ),
                        ),
                      ),
                    ),
                  AnimatedContainer(
                    duration: _replyDragOffset > 0.0
                        ? Duration.zero
                        : const Duration(milliseconds: 180),
                    curve: Curves.easeOutCubic,
                    transform: Matrix4.translationValues(_replyDragOffset, 0.0, 0.0),
                    child: Align(
                      alignment: isMe ? Alignment.centerRight : Alignment.centerLeft,
                      child: GestureDetector(
                        onTap: widget.message.status == MessageStatus.failed ? widget.onRetry : null,
                        onLongPress: widget.onLongPress,
                        child: bubbleContent,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _buildStatusIcon(BuildContext context, {required bool isFileCard}) {
    final isDark = LiquidGlassTheme.isDark(context);
    final subtleTick = isFileCard
        ? LiquidGlassTheme.inkMuted(context)
        : const Color(0xFFFFFFFF).withValues(alpha: 0.76);
    final readTick = isFileCard
        ? (isDark ? const Color(0xFF6BC5E8) : const Color(0xFF1F6F99))
        : const Color(0xFF9EE3FA);

    switch (widget.message.status) {
      case MessageStatus.sending:
        return Icon(CupertinoIcons.clock, size: 11.5, color: subtleTick);
      case MessageStatus.sent:
        return Icon(CupertinoIcons.checkmark, size: 13, color: subtleTick);
      case MessageStatus.delivered:
      case MessageStatus.received:
        return SizedBox(
          width: 18,
          height: 13,
          child: Stack(
            alignment: Alignment.centerLeft,
            children: [
              Positioned(left: 0, child: Icon(CupertinoIcons.checkmark, size: 13, color: subtleTick)),
              Positioned(left: 4.5, child: Icon(CupertinoIcons.checkmark, size: 13, color: subtleTick)),
            ],
          ),
        );
      case MessageStatus.read:
        return SizedBox(
          width: 18,
          height: 13,
          child: Stack(
            alignment: Alignment.centerLeft,
            children: [
              Positioned(left: 0, child: Icon(CupertinoIcons.checkmark, size: 13, color: readTick)),
              Positioned(left: 4.5, child: Icon(CupertinoIcons.checkmark, size: 13, color: readTick)),
            ],
          ),
        );
      case MessageStatus.failed:
      case MessageStatus.cancelled:
        return Icon(
          CupertinoIcons.exclamationmark_circle_fill,
          size: 13.5,
          color: isFileCard
              ? LiquidGlassTheme.alertSurface(context)
              : LiquidGlassTheme.mintMist,
        );
    }
  }

  Widget _buildFileCard(BuildContext context, {double maxCardWidth = 330.0}) {
    final fileName = widget.message.fileName ?? 'File';
    final hasLocalPath = _hasLocalFile && widget.message.filePath != null;
    final isFailed = widget.message.status == MessageStatus.failed ||
        widget.message.status == MessageStatus.cancelled;
    final isDownloading = widget.message.transferProgress < 1.0 && !isFailed;
    final isDark = LiquidGlassTheme.isDark(context);
    final ink = LiquidGlassTheme.ink(context);
    final inkMuted = LiquidGlassTheme.inkMuted(context);
    final accent = LiquidGlassTheme.primary;
    final accentInk = LiquidGlassTheme.accentInk(context);

    final stoppedAt = widget.message.transferStoppedAt ?? widget.message.timestamp;
    final elapsed = DateTime.now().difference(stoppedAt);
    final isWithin30Min = elapsed.inMinutes < 30;
    final remainingSec = ((30 * 60) - elapsed.inSeconds).clamp(0, 1800);
    final remM = remainingSec ~/ 60;
    final remS = remainingSec % 60;
    final countdownStr = '${remM.toString().padLeft(2, '0')}:${remS.toString().padLeft(2, '0')}';
    final pct = (widget.message.pausedProgress != null && widget.message.pausedProgress! > 0)
        ? (widget.message.pausedProgress! * 100).toInt()
        : (widget.message.transferProgress * 100).toInt();

    final isQueued = widget.isQueuedBehindPriority ||
        (widget.message.transferSpeed?.toLowerCase().contains('queued') ?? false);
    final isWaiting = widget.message.isMe &&
        !isQueued &&
        widget.message.transferProgress <= 0.01 &&
        (widget.message.transferSpeed == null || widget.message.transferSpeed!.isEmpty);

    final Color statusAccent = isFailed
        ? LiquidGlassTheme.systemRed
        : ((isWaiting || isQueued || widget.isPriority)
            ? LiquidGlassTheme.systemOrange
            : accent);
    final alertInk = LiquidGlassTheme.alertSurface(context);

    final canOpenCompleted = !isDownloading && !isFailed;

    return GestureDetector(
      onTap: canOpenCompleted ? _openCompletedFile : null,
      child: ConstrainedBox(
        constraints: BoxConstraints(
          minWidth: math.min(200.0, maxCardWidth),
          maxWidth: maxCardWidth,
        ),
        child: LiquidGlassSurface(
          borderRadius: 22.0,
          glassStrength: 0.68,
          liveBlur: false,
          interactive: isDownloading ? 0.35 : 0.0,
          accentWetColor: statusAccent,
          padding: const EdgeInsets.all(13.0),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Container(
                    width: 44,
                    height: 44,
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        colors: [
                          statusAccent,
                          statusAccent.withValues(alpha: 0.72),
                        ],
                        begin: Alignment.topLeft,
                        end: Alignment.bottomRight,
                      ),
                      borderRadius: BorderRadius.circular(14.0),
                      boxShadow: [
                        BoxShadow(
                          color: statusAccent.withValues(alpha: 0.35),
                          blurRadius: 10,
                          offset: const Offset(0, 3),
                        ),
                      ],
                    ),
                    child: Center(
                      child: Icon(
                        isFailed ? CupertinoIcons.xmark : _getFileIcon(fileName),
                        size: 21,
                        color: LiquidGlassTheme.mintMist,
                      ),
                    ),
                  ),
                  const SizedBox(width: 12.0),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          widget.message.relativePath != null &&
                                  widget.message.relativePath!.contains('/')
                              ? widget.message.relativePath!
                              : fileName,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 14.0, fontWeight: FontWeight.w700, color: ink),
                        ),
                        const SizedBox(height: 3.0),
                        Row(
                          children: [
                            Flexible(
                              child: Text(
                                widget.message.formattedFileSize,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(fontSize: 12.0, fontWeight: FontWeight.w600, color: inkMuted),
                              ),
                            ),
                            if (isFailed) ...[
                              const SizedBox(width: 6.0),
                              Expanded(
                                child: Text(
                                  widget.message.cancelReason != null && widget.message.cancelReason!.isNotEmpty
                                      ? '· ${widget.message.cancelReason}'
                                      : '· Cancelled',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 11.5,
                                    fontWeight: FontWeight.w700,
                                    color: alertInk,
                                  ),
                                ),
                              ),
                            ] else if (!isDownloading && hasLocalPath) ...[
                              const SizedBox(width: 6.0),
                              if (widget.message.integrityVerified)
                                Icon(
                                  CupertinoIcons.checkmark_shield_fill,
                                  size: 12.5,
                                  color: LiquidGlassTheme.semanticInk(context, LiquidGlassTheme.systemGreen),
                                ),
                              if (widget.message.integrityVerified)
                                const SizedBox(width: 3.0),
                              Flexible(
                                child: Text(
                                  widget.message.integrityVerified ? 'Verified' : '· Completed',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 11.5,
                                    fontWeight: FontWeight.w700,
                                    color: LiquidGlassTheme.semanticInk(context, LiquidGlassTheme.systemGreen),
                                  ),
                                ),
                              ),
                            ] else if (!isDownloading &&
                                !isFailed &&
                                _checkedOnce &&
                                widget.message.filePath != null &&
                                widget.message.filePath!.isNotEmpty) ...[
                              const SizedBox(width: 6.0),
                              Flexible(
                                child: Text(
                                  '· Deleted from device',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 11.5,
                                    fontWeight: FontWeight.w700,
                                    color: alertInk,
                                  ),
                                ),
                              ),
                            ],
                          ],
                        ),
                      ],
                    ),
                  ),
                  if (isDownloading) ...[
                    const SizedBox(width: 8.0),
                    RubberElasticTap(
                      pressedScale: 0.86,
                      stretchLimit: 12.0,
                      stretchIntensity: 0.30,
                      borderRadius: BorderRadius.circular(18),
                      semanticLabel: 'Cancel transfer',
                      onTap: () => widget.onCancelTransfer?.call(widget.message),
                      child: Container(
                        width: 32,
                        height: 32,
                        alignment: Alignment.center,
                        decoration: BoxDecoration(
                          color: alertInk.withValues(alpha: 0.14),
                          shape: BoxShape.circle,
                          border: Border.all(color: alertInk.withValues(alpha: 0.35)),
                        ),
                        child: Icon(CupertinoIcons.xmark, size: 13, color: alertInk),
                      ),
                    ),
                  ] else if (hasLocalPath && !isFailed) ...[
                    const SizedBox(width: 8.0),
                    Container(
                      width: 30,
                      height: 30,
                      alignment: Alignment.center,
                      decoration: BoxDecoration(
                        color: accent.withValues(alpha: 0.16),
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: Icon(CupertinoIcons.arrow_up_right, size: 15, color: accentInk),
                    ),
                  ],
                ],
              ),
              if (isDownloading) ...[
                const SizedBox(height: 11.0),
                ClipRRect(
                  borderRadius: BorderRadius.circular(99),
                  child: isWaiting
                      ? LinearProgressIndicator(
                          value: null,
                          backgroundColor: isDark
                              ? LiquidGlassTheme.mintMist.withValues(alpha: 0.12)
                              : LiquidGlassTheme.obsidianPine.withValues(alpha: 0.10),
                          valueColor: AlwaysStoppedAnimation<Color>(statusAccent),
                          minHeight: 6.5,
                        )
                      : TweenAnimationBuilder<double>(
                          tween: Tween<double>(
                            end: widget.message.transferProgress.clamp(0.01, 1.0),
                          ),
                          duration: const Duration(milliseconds: 140),
                          curve: Curves.easeOut,
                          builder: (context, animatedValue, _) =>
                              LinearProgressIndicator(
                            value: animatedValue,
                            backgroundColor: isDark
                                ? LiquidGlassTheme.mintMist.withValues(alpha: 0.12)
                                : LiquidGlassTheme.obsidianPine.withValues(alpha: 0.10),
                            valueColor: AlwaysStoppedAnimation<Color>(statusAccent),
                            minHeight: 6.5,
                          ),
                        ),
                ),
                const SizedBox(height: 8.0),
                if (isWaiting)
                  Row(
                    children: [
                      Container(
                        width: 7,
                        height: 7,
                        decoration: const BoxDecoration(
                          color: LiquidGlassTheme.systemOrange,
                          shape: BoxShape.circle,
                        ),
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          'Waiting for recipient...',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w700,
                            color: LiquidGlassTheme.semanticInk(context, LiquidGlassTheme.systemOrange),
                          ),
                        ),
                      ),
                    ],
                  )
                else
                  Wrap(
                    spacing: 6.0,
                    runSpacing: 4.0,
                    alignment: WrapAlignment.spaceBetween,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Text(
                        '$pct%',
                        style: TextStyle(fontSize: 12.0, fontWeight: FontWeight.w800, color: accentInk),
                      ),
                      if (isQueued)
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                          decoration: BoxDecoration(
                            color: LiquidGlassTheme.systemOrange.withValues(alpha: 0.18),
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: Text(
                            'Queued · Priority active',
                            style: TextStyle(
                              fontSize: 10.5,
                              fontWeight: FontWeight.w700,
                              color: LiquidGlassTheme.semanticInk(context, LiquidGlassTheme.systemOrange),
                            ),
                          ),
                        )
                      else if (widget.message.transferSpeed != null && widget.message.transferSpeed!.isNotEmpty)
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                          decoration: BoxDecoration(
                            color: (widget.isPriority
                                    ? LiquidGlassTheme.systemOrange
                                    : accent)
                                .withValues(alpha: 0.16),
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: Text(
                            widget.message.transferSpeed!,
                            style: TextStyle(
                              fontSize: 11.0,
                              fontWeight: FontWeight.w700,
                              color: widget.isPriority
                                  ? LiquidGlassTheme.semanticInk(context, LiquidGlassTheme.systemOrange)
                                  : accentInk,
                            ),
                          ),
                        ),
                      if (!isQueued && widget.message.timeRemaining != null && widget.message.timeRemaining!.isNotEmpty)
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                          decoration: BoxDecoration(
                            color: LiquidGlassTheme.systemCyan.withValues(alpha: 0.14),
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: Text(
                            widget.message.timeRemaining!,
                            style: TextStyle(
                              fontSize: 11.0,
                              fontWeight: FontWeight.w700,
                              color: LiquidGlassTheme.semanticInk(context, LiquidGlassTheme.systemCyan),
                            ),
                          ),
                        ),
                    ],
                  ),
                if (widget.message.isMe && widget.showPriorityControl && widget.onTogglePriority != null) ...[
                  const SizedBox(height: 8.0),
                  RubberElasticTap(
                    pressedScale: 0.94,
                    borderRadius: BorderRadius.circular(10),
                    semanticLabel: widget.isPriority ? 'Remove Priority First' : 'Send Priority First',
                    onTap: () => widget.onTogglePriority?.call(widget.message),
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
                      decoration: BoxDecoration(
                        color: widget.isPriority
                            ? LiquidGlassTheme.systemOrange.withValues(alpha: isDark ? 0.24 : 0.16)
                            : (isDark
                                ? LiquidGlassTheme.mintMist.withValues(alpha: 0.08)
                                : LiquidGlassTheme.obsidianPine.withValues(alpha: 0.06)),
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(
                          color: widget.isPriority
                              ? LiquidGlassTheme.systemOrange.withValues(alpha: 0.55)
                              : (isDark
                                  ? LiquidGlassTheme.mintMist.withValues(alpha: 0.18)
                                  : LiquidGlassTheme.obsidianPine.withValues(alpha: 0.14)),
                        ),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            widget.isPriority ? CupertinoIcons.star_fill : CupertinoIcons.star,
                            size: 12.5,
                            color: widget.isPriority
                                ? LiquidGlassTheme.semanticInk(context, LiquidGlassTheme.systemOrange)
                                : inkMuted,
                          ),
                          const SizedBox(width: 5),
                          Text(
                            widget.isPriority ? 'Priority First' : 'Send First',
                            style: TextStyle(
                              fontSize: 11.0,
                              fontWeight: FontWeight.w700,
                              color: widget.isPriority
                                  ? LiquidGlassTheme.semanticInk(context, LiquidGlassTheme.systemOrange)
                                  : inkMuted,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ],
              if (isFailed) ...[
                if (widget.message.cacheCleared)
                  Container(
                    margin: const EdgeInsets.only(top: 9.0),
                    padding: const EdgeInsets.all(9.0),
                    decoration: BoxDecoration(
                      color: alertInk.withValues(alpha: isDark ? 0.14 : 0.08),
                      borderRadius: BorderRadius.circular(12.0),
                      border: Border.all(color: alertInk.withValues(alpha: 0.32)),
                    ),
                    child: Row(
                      children: [
                        Icon(CupertinoIcons.trash_fill, size: 14, color: alertInk),
                        const SizedBox(width: 7),
                        Expanded(
                          child: Text(
                            'Transfer cancelled · Partial file deleted. Sending again starts at 0%.',
                            style: TextStyle(
                              fontSize: 11.2,
                              fontWeight: FontWeight.w600,
                              color: alertInk,
                            ),
                          ),
                        ),
                      ],
                    ),
                  )
                else if (isWithin30Min && remainingSec > 0)
                  Container(
                    margin: const EdgeInsets.only(top: 10.0),
                    padding: const EdgeInsets.all(10.0),
                    decoration: BoxDecoration(
                      color: LiquidGlassTheme.systemOrange.withValues(alpha: isDark ? 0.14 : 0.10),
                      borderRadius: BorderRadius.circular(14.0),
                      border: Border.all(color: LiquidGlassTheme.systemOrange.withValues(alpha: 0.42)),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Icon(
                              CupertinoIcons.timer,
                              size: 14,
                              color: LiquidGlassTheme.semanticInk(context, LiquidGlassTheme.systemOrange),
                            ),
                            const SizedBox(width: 6),
                            Expanded(
                              child: Text(
                                'Resumable for $countdownStr',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.w800,
                                  color: LiquidGlassTheme.semanticInk(context, LiquidGlassTheme.systemOrange),
                                ),
                              ),
                            ),
                            if (pct > 0) ...[
                              const SizedBox(width: 6),
                              Container(
                                padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                                decoration: BoxDecoration(
                                  color: LiquidGlassTheme.systemOrange.withValues(alpha: 0.22),
                                  borderRadius: BorderRadius.circular(6),
                                ),
                                child: Text(
                                  widget.message.isMe ? 'Paused at $pct%' : 'Saved at $pct%',
                                  style: TextStyle(
                                    fontSize: 10.5,
                                    fontWeight: FontWeight.w800,
                                    color: LiquidGlassTheme.semanticInk(context, LiquidGlassTheme.systemOrange),
                                  ),
                                ),
                              ),
                            ],
                          ],
                        ),
                        const SizedBox(height: 5),
                        Text(
                          widget.message.isMe
                              ? 'Partial file cached on recipient device. Tap resume below to continue from $pct%.'
                              : 'Partial file saved for 30 min. Resending will continue directly from $pct%.',
                          style: TextStyle(
                            fontSize: 11.2,
                            height: 1.35,
                            color: LiquidGlassTheme.inkSecondary(context),
                          ),
                        ),
                        if (widget.message.isMe && widget.onRetryTransfer != null) ...[
                          const SizedBox(height: 9),
                          LiquidGlassProminentButton(
                            onTap: () => widget.onRetryTransfer?.call(widget.message),
                            height: 40,
                            borderRadius: 12,
                            gradient: LiquidGlassTheme.amberGradient,
                            glowColor: LiquidGlassTheme.systemOrange,
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                const Icon(CupertinoIcons.arrow_clockwise, size: 13.5, color: Color(0xFFFFFFFF)),
                                const SizedBox(width: 6),
                                Flexible(
                                  child: Text(
                                    pct > 0 ? 'Resume Transfer ($pct% cached)' : 'Retry Transfer',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: Color(0xFFFFFFFF)),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                        if (widget.onCancelTransferAnyway != null) ...[
                          const SizedBox(height: 7),
                          RubberElasticTap(
                            pressedScale: 0.94,
                            borderRadius: BorderRadius.circular(11),
                            semanticLabel: 'Cancel Anyway',
                            onTap: () => widget.onCancelTransferAnyway?.call(widget.message),
                            child: Container(
                              width: double.infinity,
                              height: 36,
                              alignment: Alignment.center,
                              decoration: BoxDecoration(
                                color: alertInk.withValues(alpha: isDark ? 0.16 : 0.10),
                                borderRadius: BorderRadius.circular(11),
                                border: Border.all(
                                  color: alertInk.withValues(alpha: 0.40),
                                  width: 0.9,
                                ),
                              ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Icon(CupertinoIcons.xmark_circle_fill, size: 13.5, color: alertInk),
                                  const SizedBox(width: 6),
                                  Flexible(
                                    child: Text(
                                      'Cancel Anyway',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 12.0,
                                        fontWeight: FontWeight.w700,
                                        color: alertInk,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                  )
                else
                  Container(
                    margin: const EdgeInsets.only(top: 9.0),
                    padding: const EdgeInsets.all(9.0),
                    decoration: BoxDecoration(
                      color: alertInk.withValues(alpha: isDark ? 0.14 : 0.08),
                      borderRadius: BorderRadius.circular(12.0),
                      border: Border.all(color: alertInk.withValues(alpha: 0.32)),
                    ),
                    child: Row(
                      children: [
                        Icon(CupertinoIcons.exclamationmark_triangle_fill, size: 14, color: alertInk),
                        const SizedBox(width: 7),
                        Expanded(
                          child: Text(
                            'Transfer cancelled · 30-min cache expired. Retrying starts at 0%.',
                            style: TextStyle(
                              fontSize: 11.2,
                              fontWeight: FontWeight.w500,
                              color: alertInk,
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
    );
  }

  Widget _buildCallLogItem(BuildContext context) {
    final isVideo = widget.message.callType == 'video';
    final callStatus = widget.message.callStatus;
    final isMissed = callStatus == 'missed';
    final isDeclined = callStatus == 'declined';
    final isCancelled = callStatus == 'cancelled';
    final isOutgoing = widget.message.isMe;
    final duration = widget.message.callDuration ?? 0;
    final timeStr = _timeFmt.format(widget.message.timestamp);

    final Color iconColor = (isMissed || isDeclined)
        ? LiquidGlassTheme.alertSurface(context)
        : LiquidGlassTheme.accentInk(context);
    final IconData icon = isOutgoing && !isMissed && !isDeclined
        ? CupertinoIcons.phone_arrow_up_right
        : CupertinoIcons.phone_arrow_down_left;
    final String statusText = isMissed
        ? (isVideo ? 'Missed Video Call' : 'Missed Call')
        : isDeclined
            ? (isVideo ? 'Declined Video Call' : 'Declined Call')
            : isCancelled
                ? (isVideo ? 'Cancelled Video Call' : 'Cancelled Call')
                : (isOutgoing
                    ? (isVideo ? 'Outgoing Video Call' : 'Outgoing Call')
                    : (isVideo ? 'Incoming Video Call' : 'Incoming Call'));

    String durationText = '';
    if (duration > 0) {
      final mins = duration ~/ 60;
      final secs = duration % 60;
      durationText = '${mins.toString().padLeft(2, '0')}:${secs.toString().padLeft(2, '0')}';
    }

    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 6.0),
        child: LiquidGlassSurface(
          borderRadius: 18.0,
          glassStrength: 0.55,
          liveBlur: false,
          padding: const EdgeInsets.symmetric(horizontal: 14.0, vertical: 8.0),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 15, color: iconColor),
              const SizedBox(width: 8.0),
              Flexible(
                child: Text(
                  statusText,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w700,
                    color: LiquidGlassTheme.ink(context),
                  ),
                ),
              ),
              if (durationText.isNotEmpty) ...[
                const SizedBox(width: 6.0),
                Text(
                  '($durationText)',
                  style: TextStyle(fontSize: 11.5, color: LiquidGlassTheme.inkMuted(context)),
                ),
              ],
              const SizedBox(width: 8.0),
              Text(
                timeStr,
                style: TextStyle(fontSize: 10.5, color: LiquidGlassTheme.inkMuted(context)),
              ),
            ],
          ),
        ),
      ),
    );
  }

  IconData _getFileIcon(String fileName) {
    final ext = fileName.split('.').last.toLowerCase();
    switch (ext) {
      case 'pdf':
        return CupertinoIcons.doc_text_fill;
      case 'doc':
      case 'docx':
        return CupertinoIcons.doc_fill;
      case 'xls':
      case 'xlsx':
        return CupertinoIcons.table_fill;
      case 'ppt':
      case 'pptx':
        return CupertinoIcons.chart_bar_square_fill;
      case 'jpg':
      case 'jpeg':
      case 'png':
      case 'gif':
      case 'webp':
        return CupertinoIcons.photo_fill;
      case 'mp4':
      case 'mov':
      case 'avi':
      case 'mkv':
        return CupertinoIcons.film_fill;
      case 'mp3':
      case 'wav':
      case 'flac':
      case 'aac':
        return CupertinoIcons.music_note;
      case 'zip':
      case 'rar':
      case '7z':
      case 'tar':
      case 'gz':
        return CupertinoIcons.archivebox_fill;
      case 'apk':
        return CupertinoIcons.device_phone_portrait;
      default:
        return CupertinoIcons.doc_fill;
    }
  }
}
