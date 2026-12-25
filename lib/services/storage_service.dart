import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';
import '../models/app_settings.dart';
import '../models/chat_message.dart';
import '../models/peer_device.dart';
import 'native_audio_service.dart';

class StorageService extends ChangeNotifier {
  static const String _settingsKey = 'tapsend_settings';
  static const String _messagesPrefix = 'tapsend_msg_';
  static const String _legacyMessagesPrefix = 'landrop_msg_';
  static const String _knownPeersKey = 'tapsend_known_peers';
  static const String _hiddenChatsKey = 'tapsend_hidden_chats';

  late SharedPreferences _prefs;
  late AppSettings _settings;
  final Set<String> _hiddenPeerIds = <String>{};
  final Map<String, Future<void>> _peerWriteQueues = <String, Future<void>>{};
  final Map<String, List<ChatMessage>> _chatCache = <String, List<ChatMessage>>{};
  final Map<String, String> _peerIdByFileKey = <String, String>{};
  Directory? _chatDir;
  final StreamController<String> _messagesChangedCtrl =
      StreamController<String>.broadcast();
  List<PeerDevice>? _cachedKnownPeers;

  /// Emits the `peerId` whenever a conversation is saved or cleared so split-view
  /// chat lists stay live without relying on `Navigator.pop`.
  Stream<String> get messagesChangedStream => _messagesChangedCtrl.stream;

  void _emitMessagesChanged(String peerId) {
    if (peerId.isNotEmpty && !_messagesChangedCtrl.isClosed) {
      _messagesChangedCtrl.add(peerId);
    }
  }

  /// Serializes read-modify-write operations on a peer's message log so concurrent
  /// incoming messages, receipts, calls, and outbox flushes cannot overwrite each other.
  /// When [mutator] returns `false`, persistence is skipped to avoid unnecessary writes.
  Future<void> updateMessages(
    String peerId,
    FutureOr<bool> Function(List<ChatMessage> messages) mutator,
  ) {
    return updateMessagesWithResult<void>(peerId, (messages) async {
      final changed = await mutator(messages);
      return (changed, null);
    });
  }

  /// Serialized read-modify-write on a peer's message log returning `(changed, result)`.
  Future<T> updateMessagesWithResult<T>(
    String peerId,
    FutureOr<(bool, T)> Function(List<ChatMessage> messages) mutator,
  ) {
    final prev = _peerWriteQueues[peerId] ?? Future<void>.value();
    final completer = Completer<T>();
    late final Future<void> next;
    next = prev.catchError((_) {}).then((_) async {
      try {
        final current = await loadMessages(peerId);
        final (changed, res) = await mutator(current);
        if (changed) {
          await saveMessages(peerId, current);
        }
        completer.complete(res);
      } catch (e, st) {
        completer.completeError(e, st);
      } finally {
        if (identical(_peerWriteQueues[peerId], next)) {
          _peerWriteQueues.remove(peerId);
        }
      }
    });
    _peerWriteQueues[peerId] = next;
    return completer.future;
  }

  AppSettings get settings => _settings;

  String _chatFileKey(String peerId) =>
      sha256.convert(utf8.encode(peerId)).toString().substring(0, 32);

  File? _chatFileForPeer(String peerId) {
    final dir = _chatDir;
    if (dir == null || peerId.isEmpty) return null;
    final key = _chatFileKey(peerId);
    _peerIdByFileKey[key] = peerId;
    return File('${dir.path}${Platform.pathSeparator}$key.json');
  }

  Future<void> init({Directory? chatDirOverride}) async {
    _cachedKnownPeers = null;
    _chatCache.clear();
    _peerIdByFileKey.clear();
    _prefs = await SharedPreferences.getInstance();
    try {
      Directory? cdir = chatDirOverride;
      if (cdir == null && !Platform.environment.containsKey('FLUTTER_TEST')) {
        final docs = await getApplicationDocumentsDirectory();
        cdir = Directory('${docs.path}${Platform.pathSeparator}tapsend_chats');
      }
      if (cdir != null) {
        if (!await cdir.exists()) {
          await cdir.create(recursive: true);
        }
        _chatDir = cdir;
        await for (final entity in cdir.list()) {
          if (entity is! File || !entity.path.endsWith('.json')) continue;
          final name = entity.uri.pathSegments.last;
          final key = name.substring(0, name.length - '.json'.length);
          try {
            final decoded = jsonDecode(await entity.readAsString());
            if (decoded is Map<String, dynamic> && decoded['peerId'] is String) {
              final pid = decoded['peerId'] as String;
              if (pid.isNotEmpty) _peerIdByFileKey[key] = pid;
            }
          } catch (_) {}
        }
      } else {
        _chatDir = null;
      }
    } catch (_) {
      // Gracefully fall back to SharedPreferences when documents dir is unavailable.
      _chatDir = null;
    }
    _hiddenPeerIds
      ..clear()
      ..addAll(_prefs.getStringList(_hiddenChatsKey) ?? const <String>[]);
    final settingsJson = _prefs.getString(_settingsKey) ?? _prefs.getString('landrop_settings');

    if (settingsJson != null) {
      try {
        _settings = AppSettings.fromJson(jsonDecode(settingsJson));
      } catch (e) {
        debugPrint('Error parsing saved settings, resetting: $e');
        _settings = await _createDefaultSettings();
      }
    } else {
      _settings = await _createDefaultSettings();
    }

    // Auto-update deviceName to real hardware device model name
    if (Platform.isAndroid || Platform.isIOS) {
      final realModelName = await NativeAudioService.getDeviceName();
      if (realModelName.isNotEmpty) {
        final current = _settings.deviceName;
        final needsUpdate = current.isEmpty ||
            current == 'Device' ||
            current == 'Android' ||
            current == 'iPhone' ||
            current == 'iPad' ||
            current == 'I2221' ||
            current == '23043RP34I' ||
            current.contains('I2221') ||
            current.contains('23043RP34I') ||
            current == 'Android Device' ||
            current == 'iOS Device' ||
            current == 'LanDrop Device' ||
            current == 'Aaru Talks Device' ||
            current == 'Tap to Send Device' ||
            current == 'Tap Send Device' ||
            current == 'Nearby Device';
        if (needsUpdate) {
          _settings.deviceName = realModelName;
          await saveSettings();
        }
      }
      final osName = await NativeAudioService.getOsDeviceName();
      if (osName.isNotEmpty && _settings.osDeviceName != osName) {
        _settings.osDeviceName = osName;
        await saveSettings();
      }
    }

    // Normalize accidental duplicate trailing "Tap Send/Tap Send" on mobile only.
    // Desktop is intentionally excluded so a custom folder nested inside a "Tap Send"
    // directory (e.g. a dev workspace) is never redirected up into its parent folder.
    if (Platform.isAndroid || Platform.isIOS) {
      final normalized = normalizeDuplicateTapSendSuffix(_settings.saveDirectory);
      if (normalized != _settings.saveDirectory) {
        _settings.saveDirectory = normalized;
        await saveSettings();
      }
    }

    // Ensure save directory exists
    if (_settings.saveDirectory.isNotEmpty) {
      final dir = Directory(_settings.saveDirectory);
      if (!await dir.exists()) {
        try {
          await dir.create(recursive: true);
        } catch (_) {}
      }
    }
  }

  Future<AppSettings> _createDefaultSettings() async {
    String deviceName = 'Device';
    if (Platform.isAndroid || Platform.isIOS) {
      final name = await NativeAudioService.getDeviceName();
      deviceName = name.isNotEmpty ? name : (Platform.isIOS ? 'iPhone' : 'Android Device');
    } else if (Platform.isWindows) {
      deviceName = Platform.environment['COMPUTERNAME'] ?? 'Windows PC';
    } else if (Platform.isMacOS) {
      deviceName = Platform.environment['USER'] != null
          ? "${Platform.environment['USER']}'s Mac"
          : 'Mac';
    } else if (Platform.isLinux) {
      final host = Platform.localHostname.trim();
      deviceName = (host.isNotEmpty && host != 'localhost')
          ? host
          : (Platform.environment['USER'] != null
              ? "${Platform.environment['USER']}'s Linux"
              : 'Linux Device');
    }

    final defaultDir = await _getDefaultSaveDirectory();
    final deviceId = const Uuid().v4();
    return AppSettings(
      deviceId: deviceId,
      deviceName: deviceName,
      saveDirectory: defaultDir,
      autoAcceptFiles: true,
      autoAnswerCalls: false,
    );
  }

  /// Collapses an accidental duplicated trailing `Tap Send/Tap Send` suffix into a
  /// single `Tap Send` directory without touching non-matching custom paths.
  static String normalizeDuplicateTapSendSuffix(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return raw;
    final match = RegExp(
      r'^(.*?)([\\/]+)tap send([\\/]+)tap send[\\/]*$',
      caseSensitive: false,
    ).firstMatch(trimmed);
    if (match == null) return raw;
    final prefix = match.group(1) ?? '';
    final sep = match.group(2)?.substring(0, 1) ?? Platform.pathSeparator;
    final leafMatch = RegExp(
      r'tap send(?=[\\/]+tap send[\\/]*$)',
      caseSensitive: false,
    ).firstMatch(trimmed);
    final originalLeaf = leafMatch?.group(0) ?? 'Tap Send';
    return '$prefix$sep$originalLeaf';
  }

  Future<String> _getDefaultSaveDirectory() async {
    try {
      Directory? baseDir;
      if (Platform.isAndroid) {
        baseDir = Directory('/storage/emulated/0/Download');
      } else if (Platform.isWindows || Platform.isMacOS || Platform.isLinux) {
        baseDir = await getDownloadsDirectory();
      }

      baseDir ??= await getApplicationDocumentsDirectory();
      final trimmedBase = baseDir.path.replaceAll(RegExp(r'[\\/]+$'), '');
      final baseLeaf = trimmedBase.split(RegExp(r'[\\/]')).last;
      final target = baseLeaf.toLowerCase() == 'tap send'
          ? Directory(trimmedBase)
          : Directory('$trimmedBase${Platform.pathSeparator}Tap Send');
      if (!await target.exists()) {
        await target.create(recursive: true);
      }
      return target.path;
    } catch (e) {
      try {
        final fallback = await getApplicationDocumentsDirectory();
        return fallback.path;
      } catch (_) {
        final tempTarget = Directory('${Directory.systemTemp.path}${Platform.pathSeparator}TapSend');
        try {
          if (!await tempTarget.exists()) {
            await tempTarget.create(recursive: true);
          }
        } catch (_) {}
        return tempTarget.path;
      }
    }
  }

  Future<void> saveSettings() async {
    await _prefs.setString(_settingsKey, jsonEncode(_settings.toJson()));
    notifyListeners();
  }

  Future<List<ChatMessage>> loadMessages(String peerId) async {
    final cached = _chatCache[peerId];
    if (cached != null) {
      return List<ChatMessage>.from(cached);
    }

    final file = _chatFileForPeer(peerId);
    if (file != null && await file.exists()) {
      try {
        final decoded = jsonDecode(await file.readAsString());
        final rawItems = (decoded is Map<String, dynamic>) ? decoded['messages'] : null;
        if (rawItems is List) {
          final seenIds = <String>{};
          final messages = <ChatMessage>[];
          for (final item in rawItems) {
            if (item is! Map) continue;
            try {
              final m = ChatMessage.fromJson(
                Map<String, dynamic>.from(item),
                myDeviceId: _settings.deviceId,
              );
              if (m.id.isNotEmpty && !seenIds.contains(m.id)) {
                seenIds.add(m.id);
                messages.add(m);
              }
            } catch (_) {}
          }
          _chatCache[peerId] = messages;
          return List<ChatMessage>.from(messages);
        }
      } catch (_) {}
    }

    final rawList = _prefs.getStringList('$_messagesPrefix$peerId') ??
        _prefs.getStringList('$_legacyMessagesPrefix$peerId') ??
        [];
    final seenIds = <String>{};
    final messages = <ChatMessage>[];
    for (final s in rawList) {
      try {
        final m = ChatMessage.fromJson(jsonDecode(s), myDeviceId: _settings.deviceId);
        if (m.id.isNotEmpty && !seenIds.contains(m.id)) {
          seenIds.add(m.id);
          messages.add(m);
        }
      } catch (_) {}
    }
    _chatCache[peerId] = messages;
    // One-time transparent migration out of SharedPreferences into per-peer file.
    if (file != null && rawList.isNotEmpty) {
      await _writeChatFileAtomic(file, peerId, messages);
      await _prefs.remove('$_messagesPrefix$peerId');
      await _prefs.remove('$_legacyMessagesPrefix$peerId');
    }
    return List<ChatMessage>.from(messages);
  }

  Future<void> _writeChatFileAtomic(
    File file,
    String peerId,
    List<ChatMessage> messages,
  ) async {
    final tmp = File('${file.path}.tmp');
    final payload = jsonEncode({
      'peerId': peerId,
      'messages': messages.map((m) => m.toJson()).toList(),
    });
    await tmp.writeAsString(payload);
    await tmp.rename(file.path);
  }

  Future<void> saveMessages(String peerId, List<ChatMessage> messages) async {
    final seenIds = <String>{};
    final unique = <ChatMessage>[];
    for (final m in messages) {
      if (m.id.isNotEmpty && !seenIds.contains(m.id)) {
        seenIds.add(m.id);
        unique.add(m);
      }
    }
    _chatCache[peerId] = List<ChatMessage>.from(unique);
    final file = _chatFileForPeer(peerId);
    if (file != null) {
      try {
        await _writeChatFileAtomic(file, peerId, unique);
        if (_prefs.containsKey('$_messagesPrefix$peerId')) {
          await _prefs.remove('$_messagesPrefix$peerId');
        }
        if (_prefs.containsKey('$_legacyMessagesPrefix$peerId')) {
          await _prefs.remove('$_legacyMessagesPrefix$peerId');
        }
        _emitMessagesChanged(peerId);
        return;
      } catch (_) {}
    }
    final rawList = unique.map((m) => jsonEncode(m.toJson())).toList();
    await _prefs.setStringList('$_messagesPrefix$peerId', rawList);
    _emitMessagesChanged(peerId);
  }

  List<String> getChatPeerIds() {
    try {
      final ids = <String>{..._peerIdByFileKey.values};
      for (final k in _prefs.getKeys()) {
        if (k.startsWith(_messagesPrefix)) {
          ids.add(k.substring(_messagesPrefix.length));
        } else if (k.startsWith(_legacyMessagesPrefix)) {
          ids.add(k.substring(_legacyMessagesPrefix.length));
        }
      }
      return ids.toList();
    } catch (_) {
      return [];
    }
  }

  Future<void> clearChat(String peerId) {
    final prev = _peerWriteQueues[peerId] ?? Future<void>.value();
    final completer = Completer<void>();
    late final Future<void> next;
    next = prev.catchError((_) {}).then((_) async {
      try {
        _chatCache.remove(peerId);
        final file = _chatFileForPeer(peerId);
        if (file != null) {
          _peerIdByFileKey.remove(_chatFileKey(peerId));
          try {
            if (await file.exists()) await file.delete();
          } catch (_) {}
          try {
            final tmp = File('${file.path}.tmp');
            if (await tmp.exists()) await tmp.delete();
          } catch (_) {}
        }
        await _prefs.remove('$_messagesPrefix$peerId');
        await _prefs.remove('$_legacyMessagesPrefix$peerId');
        _emitMessagesChanged(peerId);
        completer.complete();
      } catch (e, st) {
        completer.completeError(e, st);
      } finally {
        if (identical(_peerWriteQueues[peerId], next)) {
          _peerWriteQueues.remove(peerId);
        }
      }
    });
    _peerWriteQueues[peerId] = next;
    return completer.future;
  }

  @override
  void dispose() {
    _messagesChangedCtrl.close();
    super.dispose();
  }

  Set<String> get hiddenChatPeerIds => Set<String>.unmodifiable(_hiddenPeerIds);

  bool isChatHidden(String peerId) => _hiddenPeerIds.contains(peerId);

  Future<void> hideChatPeer(
    String peerId, {
    Iterable<String> extraIds = const <String>[],
  }) async {
    bool changed = false;
    if (peerId.isNotEmpty && _hiddenPeerIds.add(peerId)) {
      changed = true;
    }
    for (final id in extraIds) {
      if (id.isNotEmpty && _hiddenPeerIds.add(id)) {
        changed = true;
      }
    }
    if (changed) {
      notifyListeners();
    }
    try {
      await _prefs.setStringList(_hiddenChatsKey, _hiddenPeerIds.toList());
    } catch (_) {}
  }

  Future<void> unhideChatPeer(
    String peerId, {
    Iterable<String> extraIds = const <String>[],
  }) async {
    bool changed = false;
    if (peerId.isNotEmpty && _hiddenPeerIds.remove(peerId)) {
      changed = true;
    }
    for (final id in extraIds) {
      if (id.isNotEmpty && _hiddenPeerIds.remove(id)) {
        changed = true;
      }
    }
    if (!changed) return;
    notifyListeners();
    try {
      await _prefs.setStringList(_hiddenChatsKey, _hiddenPeerIds.toList());
    } catch (_) {}
  }

  /// Permanently erases all chat messages for [peerId], removes matching
  /// known-peer entries by ID, and keeps matched peer IDs hidden from the
  /// Chats list until chatting starts again.
  Future<List<String>> clearAllChatsForPeer({
    required String peerId,
    String? peerName,
    String? peerIp,
  }) async {
    final removedIds = <String>{peerId};

    await clearChat(peerId);

    for (final keyId in getChatPeerIds()) {
      if (keyId == peerId) {
        await clearChat(keyId);
        removedIds.add(keyId);
        continue;
      }
      final msgs = await loadMessages(keyId);
      final matchesPeer = msgs.any(
        (m) => m.senderId == peerId || m.receiverId == peerId,
      );
      if (matchesPeer) {
        await clearChat(keyId);
        removedIds.add(keyId);
      }
    }

    try {
      final knownPeers = await loadKnownPeers();
      final beforeLen = knownPeers.length;
      knownPeers.removeWhere((p) {
        if (p.id == peerId || removedIds.contains(p.id)) {
          removedIds.add(p.id);
          return true;
        }
        return false;
      });
      if (knownPeers.length != beforeLen) {
        await saveKnownPeers(knownPeers);
      }
    } catch (_) {}

    await hideChatPeer(peerId, extraIds: removedIds);
    return removedIds.toList();
  }

  Future<void> clearAllChats() async {
    try {
      final pending = List<Future<void>>.from(_peerWriteQueues.values);
      if (pending.isNotEmpty) {
        await Future.wait(pending.map((f) => f.catchError((_) {})));
      }
      _chatCache.clear();
      _peerIdByFileKey.clear();
      final dir = _chatDir;
      if (dir != null && await dir.exists()) {
        await for (final entity in dir.list()) {
          if (entity is File &&
              (entity.path.endsWith('.json') || entity.path.endsWith('.json.tmp'))) {
            try {
              await entity.delete();
            } catch (_) {}
          }
        }
      }
      final keys = _prefs
          .getKeys()
          .where((k) =>
              k.startsWith(_messagesPrefix) ||
              k.startsWith(_legacyMessagesPrefix))
          .toList();
      for (final k in keys) {
        await _prefs.remove(k);
      }
      notifyListeners();
    } catch (_) {}
  }

  Future<void> clearAllKnownPeers() async {
    try {
      _cachedKnownPeers = <PeerDevice>[];
      await _prefs.remove(_knownPeersKey);
      notifyListeners();
    } catch (_) {}
  }

  Future<void> deleteMessage(String peerId, String messageId) async {
    await updateMessages(peerId, (messages) {
      final before = messages.length;
      messages.removeWhere((m) => m.id == messageId);
      return messages.length != before;
    });
  }

  Future<void> markMessageDeletedForEveryone(String peerId, String messageId) async {
    await updateMessages(peerId, (messages) {
      for (final m in messages) {
        if (m.id == messageId) {
          m.isDeleted = true;
          m.content = '🚫 This message was deleted';
          return true;
        }
      }
      return false;
    });
  }

  List<PeerDevice> getKnownPeersSync() {
    final cached = _cachedKnownPeers;
    if (cached != null) {
      return List<PeerDevice>.from(cached);
    }
    try {
      final rawList = _prefs.getStringList(_knownPeersKey) ?? [];
      final decoded = <PeerDevice>[];
      for (final s in rawList) {
        try {
          final json = jsonDecode(s);
          if (json is Map<String, dynamic>) {
            decoded.add(PeerDevice.fromJson(json));
          }
        } catch (_) {}
      }
      _cachedKnownPeers = decoded;
      return List<PeerDevice>.from(decoded);
    } catch (_) {
      return [];
    }
  }

  Future<List<PeerDevice>> loadKnownPeers() async {
    return getKnownPeersSync();
  }

  Future<void> saveKnownPeers(List<PeerDevice> peers) async {
    try {
      final seenIds = <String>{};
      final unique = <PeerDevice>[];
      for (final p in peers) {
        final lower = p.name.trim().toLowerCase();
        if (p.id.isEmpty || lower == 'device' || lower == 'peer device') continue;
        if (seenIds.contains(p.id)) continue;
        seenIds.add(p.id);
        unique.add(p);
      }
      _cachedKnownPeers = List<PeerDevice>.from(unique);
      final rawList = unique.map((p) => jsonEncode(p.toJson())).toList();
      await _prefs.setStringList(_knownPeersKey, rawList);
    } catch (_) {}
  }

  Future<void> removeKnownPeer(String peerId) async {
    try {
      final peers = await loadKnownPeers();
      peers.removeWhere((p) => p.id == peerId);
      await saveKnownPeers(peers);
      await clearChat(peerId);
      notifyListeners();
    } catch (_) {}
  }

  String? getCustomDeviceName(String ip) {
    if (ip.isEmpty) return null;
    try {
      return _prefs.getString('custom_dev_name_$ip');
    } catch (_) {
      return null;
    }
  }

  Future<void> setCustomDeviceName(String ip, String name) async {
    if (ip.isEmpty) return;
    try {
      if (name.trim().isEmpty) {
        await _prefs.remove('custom_dev_name_$ip');
      } else {
        await _prefs.setString('custom_dev_name_$ip', name.trim());
      }
      notifyListeners();
    } catch (_) {}
  }

  String? getCustomDeviceIcon(String ip) {
    if (ip.isEmpty) return null;
    try {
      return PeerDevice.normalizeIconKey(_prefs.getString('custom_dev_icon_$ip'));
    } catch (_) {
      return null;
    }
  }

  Future<void> setCustomDeviceIcon(String ip, String? iconKey) async {
    if (ip.isEmpty) return;
    try {
      final norm = PeerDevice.normalizeIconKey(iconKey);
      if (norm == null) {
        await _prefs.remove('custom_dev_icon_$ip');
      } else {
        await _prefs.setString('custom_dev_icon_$ip', norm);
      }
      notifyListeners();
    } catch (_) {}
  }

  String? getCustomPeerName(String peerId, {String? ip}) {
    try {
      if (peerId.isNotEmpty) {
        final byId = _prefs.getString('custom_peer_name_$peerId');
        if (byId != null && byId.trim().isNotEmpty) return byId.trim();
      }
      if ((peerId.isEmpty || peerId.startsWith('wifi_')) &&
          ip != null &&
          ip.isNotEmpty) {
        final byIp = _prefs.getString('custom_dev_name_$ip');
        if (byIp != null && byIp.trim().isNotEmpty) return byIp.trim();
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  Future<void> setCustomPeerName(
    String peerId,
    String name, {
    String? ip,
    bool isNonApp = false,
  }) async {
    try {
      final clean = name.trim();
      if (isNonApp || peerId.startsWith('wifi_')) {
        if (ip != null && ip.isNotEmpty) {
          if (clean.isEmpty) {
            await _prefs.remove('custom_dev_name_$ip');
          } else {
            await _prefs.setString('custom_dev_name_$ip', clean);
          }
        }
      } else if (peerId.isNotEmpty) {
        if (clean.isEmpty) {
          await _prefs.remove('custom_peer_name_$peerId');
        } else {
          await _prefs.setString('custom_peer_name_$peerId', clean);
        }
      }
      notifyListeners();
    } catch (_) {}
  }

  String? getCustomPeerIcon(String peerId, {String? ip}) {
    try {
      if (peerId.isNotEmpty) {
        final byId = PeerDevice.normalizeIconKey(
          _prefs.getString('custom_peer_icon_$peerId'),
        );
        if (byId != null) return byId;
      }
      if ((peerId.isEmpty || peerId.startsWith('wifi_')) &&
          ip != null &&
          ip.isNotEmpty) {
        return PeerDevice.normalizeIconKey(
          _prefs.getString('custom_dev_icon_$ip'),
        );
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  Future<void> setCustomPeerIcon(
    String peerId,
    String? iconKey, {
    String? ip,
    bool isNonApp = false,
  }) async {
    try {
      final norm = PeerDevice.normalizeIconKey(iconKey);
      if (isNonApp || peerId.startsWith('wifi_')) {
        if (ip != null && ip.isNotEmpty) {
          if (norm == null) {
            await _prefs.remove('custom_dev_icon_$ip');
          } else {
            await _prefs.setString('custom_dev_icon_$ip', norm);
          }
        }
      } else if (peerId.isNotEmpty) {
        if (norm == null) {
          await _prefs.remove('custom_peer_icon_$peerId');
        } else {
          await _prefs.setString('custom_peer_icon_$peerId', norm);
        }
      }
      notifyListeners();
    } catch (_) {}
  }
}
