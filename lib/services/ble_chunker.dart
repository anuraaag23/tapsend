import 'dart:typed_data';

/// 4-byte BLE GATT chunking protocol matching `BleMeshManager`:
/// - byte 0: magic `0x54` ('T')
/// - byte 1: `frameId` (`0..255` wrapping sequence)
/// - byte 2: `chunkIndex` (`0..totalChunks-1`)
/// - byte 3: `totalChunks` (`1..255`)
abstract final class BleChunker {
  static const int magic = 0x54;
  static const int headerBytes = 4;
  static const int maxFrameBytes = 16384;

  static List<Uint8List> chunk(
    Uint8List frame, {
    required int frameId,
    int maxChunkPayloadBytes = 180,
  }) {
    if (frame.isEmpty || frame.length > maxFrameBytes) {
      throw ArgumentError('Frame size ${frame.length} out of bounds');
    }
    final safePayload = maxChunkPayloadBytes.clamp(16, 480);
    final totalChunks = (frame.length + safePayload - 1) ~/ safePayload;
    if (totalChunks > 255) {
      throw ArgumentError('Chunk count $totalChunks exceeds 255');
    }
    final out = <Uint8List>[];
    for (var i = 0; i < totalChunks; i++) {
      final start = i * safePayload;
      final end = (start + safePayload > frame.length)
          ? frame.length
          : start + safePayload;
      final chunkLen = end - start;
      final packet = Uint8List(headerBytes + chunkLen)
        ..[0] = magic
        ..[1] = frameId & 0xFF
        ..[2] = i
        ..[3] = totalChunks
        ..setRange(headerBytes, headerBytes + chunkLen, frame, start);
      out.add(packet);
    }
    return out;
  }
}

class BleChunkReassembler {
  static const Duration slotTtl = Duration(seconds: 15);
  final Map<String, _AssemblySlot> _slots = <String, _AssemblySlot>{};

  Uint8List? accept(String peerKey, Uint8List chunk) {
    if (chunk.length <= BleChunker.headerBytes) return null;
    if (chunk[0] != BleChunker.magic) return null;
    final frameId = chunk[1];
    final idx = chunk[2];
    final total = chunk[3];
    if (total == 0 || idx >= total) return null;

    final now = DateTime.now();
    _slots.removeWhere((_, s) => now.difference(s.lastUpdated) > slotTtl);

    final slotKey = '$peerKey:$frameId';
    if (_slots.length >= 48 && !_slots.containsKey(slotKey)) {
      _slots.remove(_slots.keys.first);
    }

    final existing = _slots.remove(slotKey);
    final active = (existing == null || existing.total != total)
        ? _AssemblySlot(total, now)
        : existing;
    active.lastUpdated = now;
    active.parts[idx] = Uint8List.fromList(
      Uint8List.sublistView(chunk, BleChunker.headerBytes),
    );
    var runningLen = 0;
    for (final p in active.parts) {
      if (p != null) runningLen += p.length;
    }
    if (runningLen > BleChunker.maxFrameBytes) {
      return null;
    }
    // Re-insert at tail for true LRU ordering
    _slots[slotKey] = active;
    if (!active.isComplete) return null;

    _slots.remove(slotKey);
    final builder = BytesBuilder(copy: false);
    for (final part in active.parts) {
      builder.add(part!);
    }
    return builder.toBytes();
  }

  void clear() => _slots.clear();
}

class _AssemblySlot {
  _AssemblySlot(this.total, this.lastUpdated)
      : parts = List<Uint8List?>.filled(total, null);

  final int total;
  DateTime lastUpdated;
  final List<Uint8List?> parts;

  bool get isComplete => parts.every((p) => p != null);
}
