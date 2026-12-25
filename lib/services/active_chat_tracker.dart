import 'package:flutter/widgets.dart';

/// Tracks whether a chat screen is currently active and open with a specific peer.
/// Used to suppress notifications and toasts when the user is actively viewing the conversation.
class ActiveChatTracker {
  static final List<({Object token, String peerId})> _activeStack =
      <({Object token, String peerId})>[];
  static Object? _legacyToken;

  static String _normalize(String id) => id.trim().toLowerCase();

  /// The peer ID of the currently open (top-most) chat screen, or null if no chat is open.
  static String? get activePeerId =>
      _activeStack.isEmpty ? null : _activeStack.last.peerId;

  static set activePeerId(String? peerId) {
    if (peerId == null || peerId.trim().isEmpty) {
      if (_legacyToken != null) {
        exit(_legacyToken);
        _legacyToken = null;
      } else {
        _activeStack.clear();
      }
      return;
    }
    if (_legacyToken != null) {
      exit(_legacyToken);
    }
    _legacyToken = enter(peerId);
  }

  /// Registers a mounted chat screen instance for [peerId] and returns an ownership token.
  /// Passing that token to [exit] prevents an occluded route's dispose() from clearing
  /// a newer or split-pane chat screen that is still visible.
  static Object enter(String peerId) {
    final token = Object();
    final trimmed = peerId.trim();
    if (trimmed.isNotEmpty) {
      _activeStack.add((token: token, peerId: trimmed));
    }
    return token;
  }

  /// Unregisters the chat screen instance represented by [token].
  static void exit(Object? token) {
    if (token == null) return;
    _activeStack.removeWhere((entry) => identical(entry.token, token));
    if (identical(_legacyToken, token)) {
      _legacyToken = null;
    }
  }

  /// Clears all active chat entries (for tests or full navigation reset).
  static void reset() {
    _activeStack.clear();
    _legacyToken = null;
  }

  /// Whether the user is currently on the home screen.
  static bool isHomeScreenVisible = true;

  /// Returns true if the chat with [peerId] is currently open and visible in foreground.
  ///
  /// When [assumeForeground] is true (caller already confirmed native window focus),
  /// transient Flutter `inactive`/null lifecycle states (common on Windows menus/IME
  /// and Android status-bar/dialog transitions) will not falsely allow in-app banners
  /// over an actively open chat.
  static bool isChatOpenWith(String? peerId, {bool assumeForeground = false}) {
    if (peerId == null || _activeStack.isEmpty) return false;
    final normalizedTarget = _normalize(peerId);
    if (normalizedTarget.isEmpty) return false;

    if (!assumeForeground) {
      final state = WidgetsBinding.instance.lifecycleState;
      if (state != AppLifecycleState.resumed) {
        return false;
      }
    }

    return _normalize(_activeStack.last.peerId) == normalizedTarget;
  }
}
