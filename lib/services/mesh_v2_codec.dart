import 'dart:convert';
import 'dart:io' show zlib;
import 'dart:typed_data';

import 'mesh_payload_limits.dart';
import 'mesh_topology_solver.dart';

/// Compact binary wire codec for Meshenger v2 pure-Bluetooth streaming.
///
/// Design goals:
/// - Single live chat messages encode in ~95-140 bytes raw (fitting in 1 BLE 2M PHY PDU)
///   with zero JSON/Base64/zlib overhead.
/// - Bulk catch-up batches (>256B) automatically apply zlib only when it reduces size.
/// - Standard 36-char UUID strings pack into 16 raw bytes (saving 20 bytes per UUID).
/// - Strict resource limits from [MeshPayloadLimits] are enforced on every decoded frame.
class MeshV2Codec {
  const MeshV2Codec._();

  static const int frameHello = 0x01;
  static const int frameLivePush = 0x02;
  static const int frameLiveAck = 0x03;
  static const int frameSyncState = 0x04;
  static const int frameBulkBatch = 0x05;
  static const int frameBulkAck = 0x06;
  static const int frameGossip = 0x07;

  static const int flagCompressed = 1 << 0;

  static const int _tableMessages = 1;
  static const int _tableUsers = 2;
  static const int _tableBitmapChunks = 3;

  static const int _compressThresholdBytes = 256;

  // Row presence bitmask flags for compact `messages` encoding.
  static const int _msgHasConv = 1 << 0;
  static const int _msgHasRecip = 1 << 1;
  static const int _msgCustomEncoding = 1 << 2;
  static const int _msgIsDeleted = 1 << 3;
  static const int _msgNodeDiffers = 1 << 4;
  static const int _msgModifiedDiffers = 1 << 5;

  // Row presence bitmask flags for compact `users` encoding.
  static const int _userHasKey = 1 << 0;
  static const int _userIsDeleted = 1 << 1;
  static const int _userNodeDiffers = 1 << 2;
  static const int _userModifiedDiffers = 1 << 3;

  static Uint8List encodeHello({
    required String senderId,
    required int dbHash64,
    required int deepHash64,
    required List<String> neighbors,
    required Map<String, String> versionVector,
    required Uint8List windowBuckets,
    Uint8List? deepBuckets,
    List<MeshLsaRecord> lsas = const <MeshLsaRecord>[],
  }) {
    final w = _BinWriter();
    w.writeId(senderId);
    w.writeUint64(dbHash64);
    w.writeUint64(deepHash64);
    w.writeIdList(neighbors);
    w.writeVector(versionVector);
    w.writeBytes(windowBuckets);
    w.writeBytes(deepBuckets ?? Uint8List(0));
    if (lsas.isNotEmpty) {
      w.writeLsaList(lsas);
    }
    return _wrapFrame(frameHello, w.takeBytes());
  }

  static Uint8List encodeLivePush({
    required int batchId,
    required Map<String, dynamic> changeset,
  }) {
    final w = _BinWriter();
    w.writeUint32(batchId);
    w.writeChangeset(changeset);
    return _wrapFrame(frameLivePush, w.takeBytes());
  }

  static Uint8List encodeLiveAck({
    required int batchId,
    required int dbHash64,
  }) {
    final w = _BinWriter();
    w.writeUint32(batchId);
    w.writeUint64(dbHash64);
    return _wrapFrame(frameLiveAck, w.takeBytes());
  }

  static Uint8List encodeSyncState({
    required int dbHash64,
    required int deepHash64,
    required Map<String, String> versionVector,
    required Uint8List windowBuckets,
    Uint8List? deepBuckets,
  }) {
    final w = _BinWriter();
    w.writeUint64(dbHash64);
    w.writeUint64(deepHash64);
    w.writeVector(versionVector);
    w.writeBytes(windowBuckets);
    w.writeBytes(deepBuckets ?? Uint8List(0));
    return _wrapFrame(frameSyncState, w.takeBytes());
  }

  static Uint8List encodeBulkBatch({
    required int batchId,
    required bool isRepair,
    required bool hasMore,
    required Map<String, dynamic> changeset,
  }) {
    final w = _BinWriter();
    w.writeUint32(batchId);
    w.writeByte((isRepair ? 1 : 0) | (hasMore ? 2 : 0));
    w.writeChangeset(changeset);
    return _wrapFrame(frameBulkBatch, w.takeBytes());
  }

  static Uint8List encodeBulkAck({
    required int batchId,
    required int dbHash64,
    required int deepHash64,
    required Map<String, String> versionVector,
    required Uint8List windowBuckets,
  }) {
    final w = _BinWriter();
    w.writeUint32(batchId);
    w.writeUint64(dbHash64);
    w.writeUint64(deepHash64);
    w.writeVector(versionVector);
    w.writeBytes(windowBuckets);
    return _wrapFrame(frameBulkAck, w.takeBytes());
  }

  static Uint8List encodeGossip({
    required int dbHash64,
    required int deepHash64,
    required List<String> neighbors,
    required Map<String, ({int hash, int observedAtMs})> peerHashes,
    List<MeshLsaRecord> lsas = const <MeshLsaRecord>[],
  }) {
    final w = _BinWriter();
    w.writeUint64(dbHash64);
    w.writeUint64(deepHash64);
    w.writeIdList(neighbors);
    w.writeVarUint(peerHashes.length);
    for (final entry in peerHashes.entries) {
      w.writeId(entry.key);
      w.writeUint64(entry.value.hash);
      w.writeInt64(entry.value.observedAtMs);
    }
    if (lsas.isNotEmpty) {
      w.writeLsaList(lsas);
    }
    return _wrapFrame(frameGossip, w.takeBytes());
  }

  static V2Frame decodeFrame(Uint8List raw) {
    if (raw.length < 2) {
      throw const FormatException('v2 frame truncated');
    }
    if (raw.length > MeshPayloadLimits.maxCompressedBytes) {
      throw const FormatException('v2 frame exceeds size limit');
    }
    final type = raw[0];
    final flags = raw[1];
    final Uint8List body;
    if ((flags & flagCompressed) != 0) {
      body = _inflateLimited(
        raw.sublist(2),
        MeshPayloadLimits.maxDecompressedBytes,
      );
    } else {
      body = Uint8List.sublistView(raw, 2);
    }

    final r = _BinReader(body);
    switch (type) {
      case frameHello:
        final senderId = r.readId();
        final dbHash64 = r.readUint64();
        final deepHash64 = r.readUint64();
        final neighbors = r.readIdList();
        final vector = r.readVector();
        final windowBuckets = r.readBytes();
        final deepBucketsRaw = r.readBytes();
        final lsas = r.hasRemaining ? r.readLsaList() : const <MeshLsaRecord>[];
        return V2HelloFrame(
          senderId: senderId,
          dbHash64: dbHash64,
          deepHash64: deepHash64,
          neighbors: neighbors,
          versionVector: vector,
          windowBuckets: windowBuckets,
          deepBuckets: deepBucketsRaw.isEmpty ? null : deepBucketsRaw,
          lsas: lsas,
        );
      case frameLivePush:
        final batchId = r.readUint32();
        final changeset = r.readChangeset();
        MeshPayloadLimits.validateChangeset(changeset);
        return V2LivePushFrame(batchId: batchId, changeset: changeset);
      case frameLiveAck:
        final batchId = r.readUint32();
        final dbHash64 = r.readUint64();
        return V2LiveAckFrame(batchId: batchId, dbHash64: dbHash64);
      case frameSyncState:
        final dbHash64 = r.readUint64();
        final deepHash64 = r.readUint64();
        final vector = r.readVector();
        final windowBuckets = r.readBytes();
        final deepBucketsRaw = r.readBytes();
        return V2SyncStateFrame(
          dbHash64: dbHash64,
          deepHash64: deepHash64,
          versionVector: vector,
          windowBuckets: windowBuckets,
          deepBuckets: deepBucketsRaw.isEmpty ? null : deepBucketsRaw,
        );
      case frameBulkBatch:
        final batchId = r.readUint32();
        final batchFlags = r.readByte();
        final changeset = r.readChangeset();
        MeshPayloadLimits.validateChangeset(changeset);
        return V2BulkBatchFrame(
          batchId: batchId,
          isRepair: (batchFlags & 1) != 0,
          hasMore: (batchFlags & 2) != 0,
          changeset: changeset,
        );
      case frameBulkAck:
        final batchId = r.readUint32();
        final dbHash64 = r.readUint64();
        final deepHash64 = r.readUint64();
        final vector = r.readVector();
        final windowBuckets = r.readBytes();
        return V2BulkAckFrame(
          batchId: batchId,
          dbHash64: dbHash64,
          deepHash64: deepHash64,
          versionVector: vector,
          windowBuckets: windowBuckets,
        );
      case frameGossip:
        final dbHash64 = r.readUint64();
        final deepHash64 = r.readUint64();
        final neighbors = r.readIdList();
        final count = r.readVarUint();
        if (count > MeshPayloadLimits.maxPeers) {
          throw const FormatException('Too many gossip peer hashes');
        }
        final peerHashes = <String, ({int hash, int observedAtMs})>{};
        for (var i = 0; i < count; i++) {
          final id = r.readId();
          final h = r.readUint64();
          final ts = r.readInt64();
          peerHashes[id] = (hash: h, observedAtMs: ts);
        }
        final lsas = r.hasRemaining ? r.readLsaList() : const <MeshLsaRecord>[];
        return V2GossipFrame(
          dbHash64: dbHash64,
          deepHash64: deepHash64,
          neighbors: neighbors,
          peerHashes: peerHashes,
          lsas: lsas,
        );
      default:
        throw FormatException('Unknown v2 frame type: $type');
    }
  }

  static Uint8List _wrapFrame(int type, Uint8List body) {
    var flags = 0;
    var payload = body;
    if (body.length > _compressThresholdBytes) {
      final compressed = zlib.encode(body);
      if (compressed.length < body.length) {
        flags |= flagCompressed;
        payload = compressed is Uint8List
            ? compressed
            : Uint8List.fromList(compressed);
      }
    }
    final out = Uint8List(2 + payload.length);
    out[0] = type & 0xFF;
    out[1] = flags & 0xFF;
    out.setRange(2, out.length, payload);
    return out;
  }

  static Uint8List _inflateLimited(Uint8List compressed, int maxBytes) {
    final sink = _BoundedSink(maxBytes);
    final decoder = zlib.decoder.startChunkedConversion(sink);
    for (var start = 0; start < compressed.length; start += 2048) {
      final end = (start + 2048).clamp(0, compressed.length);
      decoder.add(Uint8List.sublistView(compressed, start, end));
    }
    decoder.close();
    return sink.builder.takeBytes();
  }
}

sealed class V2Frame {
  const V2Frame();
}

final class V2HelloFrame extends V2Frame {
  const V2HelloFrame({
    required this.senderId,
    required this.dbHash64,
    required this.deepHash64,
    required this.neighbors,
    required this.versionVector,
    required this.windowBuckets,
    this.deepBuckets,
    this.lsas = const <MeshLsaRecord>[],
  });

  final String senderId;
  final int dbHash64;
  final int deepHash64;
  final List<String> neighbors;
  final Map<String, String> versionVector;
  final Uint8List windowBuckets;
  final Uint8List? deepBuckets;
  final List<MeshLsaRecord> lsas;
}

final class V2LivePushFrame extends V2Frame {
  const V2LivePushFrame({required this.batchId, required this.changeset});
  final int batchId;
  final Map<String, dynamic> changeset;
}

final class V2LiveAckFrame extends V2Frame {
  const V2LiveAckFrame({required this.batchId, required this.dbHash64});
  final int batchId;
  final int dbHash64;
}

final class V2SyncStateFrame extends V2Frame {
  const V2SyncStateFrame({
    required this.dbHash64,
    required this.deepHash64,
    required this.versionVector,
    required this.windowBuckets,
    this.deepBuckets,
  });

  final int dbHash64;
  final int deepHash64;
  final Map<String, String> versionVector;
  final Uint8List windowBuckets;
  final Uint8List? deepBuckets;
}

final class V2BulkBatchFrame extends V2Frame {
  const V2BulkBatchFrame({
    required this.batchId,
    required this.isRepair,
    required this.hasMore,
    required this.changeset,
  });

  final int batchId;
  final bool isRepair;
  final bool hasMore;
  final Map<String, dynamic> changeset;
}

final class V2BulkAckFrame extends V2Frame {
  const V2BulkAckFrame({
    required this.batchId,
    required this.dbHash64,
    required this.deepHash64,
    required this.versionVector,
    required this.windowBuckets,
  });

  final int batchId;
  final int dbHash64;
  final int deepHash64;
  final Map<String, String> versionVector;
  final Uint8List windowBuckets;
}

final class V2GossipFrame extends V2Frame {
  const V2GossipFrame({
    required this.dbHash64,
    required this.deepHash64,
    required this.neighbors,
    required this.peerHashes,
    this.lsas = const <MeshLsaRecord>[],
  });

  final int dbHash64;
  final int deepHash64;
  final List<String> neighbors;
  final Map<String, ({int hash, int observedAtMs})> peerHashes;
  final List<MeshLsaRecord> lsas;
}

class _BoundedSink extends ByteConversionSink {
  _BoundedSink(this.limit);
  final int limit;
  final BytesBuilder builder = BytesBuilder(copy: false);

  @override
  void add(List<int> chunk) {
    if (builder.length + chunk.length > limit) {
      throw const FormatException('Decompressed v2 frame exceeds limit');
    }
    builder.add(chunk);
  }

  @override
  void close() {}
}

class _BinWriter {
  final BytesBuilder _b = BytesBuilder(copy: false);

  Uint8List takeBytes() => _b.takeBytes();

  void writeByte(int v) => _b.addByte(v & 0xFF);

  void writeVarUint(int value) {
    var v = value;
    if (v < 0) throw ArgumentError.value(value, 'value', 'must be >= 0');
    while (v >= 0x80) {
      _b.addByte((v & 0x7F) | 0x80);
      v >>= 7;
    }
    _b.addByte(v & 0x7F);
  }

  void writeUint32(int v) {
    _b.addByte((v >> 24) & 0xFF);
    _b.addByte((v >> 16) & 0xFF);
    _b.addByte((v >> 8) & 0xFF);
    _b.addByte(v & 0xFF);
  }

  void writeUint64(int v) {
    _b.addByte((v >> 56) & 0xFF);
    _b.addByte((v >> 48) & 0xFF);
    _b.addByte((v >> 40) & 0xFF);
    _b.addByte((v >> 32) & 0xFF);
    _b.addByte((v >> 24) & 0xFF);
    _b.addByte((v >> 16) & 0xFF);
    _b.addByte((v >> 8) & 0xFF);
    _b.addByte(v & 0xFF);
  }

  void writeInt64(int v) => writeUint64(v);

  /// Packs a canonical `sql_crdt` HLC string (`<isoUtc>-<4hex>-<nodeId>`) into
  /// ~8 bytes when its embedded nodeId matches [contextNodeId], falling back
  /// losslessly to raw UTF-8 for any non-canonical HLC string.
  void writeHlc(String hlc, String contextNodeId) {
    if (contextNodeId.isNotEmpty && hlc.endsWith('-$contextNodeId')) {
      final prefixLen = hlc.length - contextNodeId.length - 1;
      if (prefixLen > 6 && hlc.codeUnitAt(prefixLen - 5) == 45) {
        final iso = hlc.substring(0, prefixLen - 5);
        final counterHex = hlc.substring(prefixLen - 4, prefixLen);
        final dt = DateTime.tryParse(iso);
        final counter = int.tryParse(counterHex, radix: 16);
        if (dt != null &&
            dt.isUtc &&
            counter != null &&
            counter >= 0 &&
            counter <= 0xFFFF) {
          final rebuilt =
              '${DateTime.fromMicrosecondsSinceEpoch(dt.microsecondsSinceEpoch, isUtc: true).toIso8601String()}-${counter.toRadixString(16).toUpperCase().padLeft(4, '0')}-$contextNodeId';
          if (rebuilt == hlc) {
            writeByte(1);
            writeVarUint(dt.microsecondsSinceEpoch);
            writeVarUint(counter);
            return;
          }
        }
      }
    }
    writeByte(0);
    writeString(hlc);
  }

  void writeBytes(Uint8List bytes) {
    writeVarUint(bytes.length);
    if (bytes.isNotEmpty) _b.add(bytes);
  }

  void writeString(String s) {
    if (s.isEmpty) {
      writeVarUint(0);
      return;
    }
    final bytes = utf8.encode(s);
    writeVarUint(bytes.length);
    _b.add(bytes);
  }

  /// Encodes standard 36-char lowercase UUIDs in 17 bytes (1 tag + 16 raw bytes),
  /// falling back to a length-prefixed UTF-8 string for arbitrary identifiers.
  void writeId(String id) {
    final uuid = _tryParseUuidBytes(id);
    if (uuid != null) {
      writeByte(1);
      _b.add(uuid);
    } else {
      writeByte(0);
      writeString(id);
    }
  }

  void writeIdList(List<String> ids) {
    writeVarUint(ids.length);
    for (final id in ids) {
      writeId(id);
    }
  }

  void writeVector(Map<String, String> vector) {
    writeVarUint(vector.length);
    for (final entry in vector.entries) {
      writeId(entry.key);
      writeString(entry.value);
    }
  }

  void writeNodeKey8(String keyHex) {
    if (keyHex.length == 16) {
      for (var i = 0; i < 16; i += 2) {
        final hi = _hexNibble(keyHex.codeUnitAt(i));
        final lo = _hexNibble(keyHex.codeUnitAt(i + 1));
        if (hi < 0 || lo < 0) {
          throw FormatException('Invalid nodeKeyHex: $keyHex');
        }
        _b.addByte((hi << 4) | lo);
      }
      return;
    }
    throw FormatException('nodeKeyHex must be 16 hex chars: $keyHex');
  }

  void writeLsaList(List<MeshLsaRecord> lsas) {
    final capped = lsas.length > MeshPayloadLimits.maxPeers
        ? lsas.sublist(0, MeshPayloadLimits.maxPeers)
        : lsas;
    writeVarUint(capped.length);
    for (final lsa in capped) {
      writeNodeKey8(lsa.nodeKeyHex);
      writeId(lsa.nodeId);
      writeVarUint(lsa.seq);
      writeByte(lsa.maxLinks.clamp(1, 15));
      writeByte(lsa.flags & 0xFF);
      final activeCapped = lsa.activeKeys.length > 16
          ? lsa.activeKeys.sublist(0, 16)
          : lsa.activeKeys;
      writeVarUint(activeCapped.length);
      for (final k in activeCapped) {
        writeNodeKey8(k);
      }
      final visCapped =
          lsa.visibleCandidates.length > MeshTopologySolver.maxLsaVisibleCandidates
              ? lsa.visibleCandidates
                  .sublist(0, MeshTopologySolver.maxLsaVisibleCandidates)
              : lsa.visibleCandidates;
      writeVarUint(visCapped.length);
      for (final c in visCapped) {
        writeNodeKey8(c.nodeKeyHex);
        writeByte(c.signalTier.clamp(1, 3));
      }
    }
  }

  void writeChangeset(Map<String, dynamic> changeset) {
    final tables = <MapEntry<int, List<dynamic>>>[];
    for (final entry in changeset.entries) {
      final rows = entry.value;
      if (rows is! List || rows.isEmpty) continue;
      final tableId = switch (entry.key) {
        'messages' => MeshV2Codec._tableMessages,
        'users' => MeshV2Codec._tableUsers,
        'bitmap_chunks' => MeshV2Codec._tableBitmapChunks,
        _ => 0,
      };
      if (tableId != 0) {
        tables.add(MapEntry(tableId, rows));
      }
    }
    writeByte(tables.length);
    for (final table in tables) {
      writeByte(table.key);
      writeVarUint(table.value.length);
      switch (table.key) {
        case MeshV2Codec._tableMessages:
          for (final rawRow in table.value) {
            _writeMessageRow(rawRow as Map);
          }
        case MeshV2Codec._tableUsers:
          for (final rawRow in table.value) {
            _writeUserRow(rawRow as Map);
          }
        case MeshV2Codec._tableBitmapChunks:
          for (final rawRow in table.value) {
            _writeBitmapRow(rawRow as Map);
          }
      }
    }
  }

  void _writeMessageRow(Map<dynamic, dynamic> row) {
    final msgId = row['msg_id']?.toString() ?? '';
    final origin = row['origin_node_id']?.toString() ?? '';
    final text = row['text_content']?.toString() ?? '';
    final ts = _asInt(row['timestamp']);
    final conv = row['conversation_id']?.toString() ?? '';
    final recip = row['recipient_node_id']?.toString() ?? '';
    final enc = row['content_encoding']?.toString() ?? 'plain';
    final deleted = _asBool(row['is_deleted']);
    final hlc = row['hlc']?.toString() ?? '';
    final nodeId = row['node_id']?.toString() ?? origin;
    final modified = row['modified']?.toString() ?? hlc;

    var mask = 0;
    if (conv.isNotEmpty) mask |= MeshV2Codec._msgHasConv;
    if (recip.isNotEmpty) mask |= MeshV2Codec._msgHasRecip;
    if (enc != 'plain' && enc.isNotEmpty) mask |= MeshV2Codec._msgCustomEncoding;
    if (deleted) mask |= MeshV2Codec._msgIsDeleted;
    if (nodeId != origin) mask |= MeshV2Codec._msgNodeDiffers;
    if (modified != hlc) mask |= MeshV2Codec._msgModifiedDiffers;

    writeByte(mask);
    writeId(msgId);
    writeId(origin);
    writeString(text);
    writeInt64(ts);
    if ((mask & MeshV2Codec._msgNodeDiffers) != 0) writeId(nodeId);
    writeHlc(hlc, nodeId);
    if ((mask & MeshV2Codec._msgHasConv) != 0) writeString(conv);
    if ((mask & MeshV2Codec._msgHasRecip) != 0) writeId(recip);
    if ((mask & MeshV2Codec._msgCustomEncoding) != 0) writeString(enc);
    if ((mask & MeshV2Codec._msgModifiedDiffers) != 0) {
      writeHlc(modified, nodeId);
    }
  }

  void _writeUserRow(Map<dynamic, dynamic> row) {
    final meshNodeId = row['mesh_node_id']?.toString() ?? '';
    final displayName = row['display_name']?.toString() ?? '';
    final ts = _asInt(row['timestamp']);
    final pubKey = row['public_key']?.toString() ?? '';
    final deleted = _asBool(row['is_deleted']);
    final hlc = row['hlc']?.toString() ?? '';
    final nodeId = row['node_id']?.toString() ?? meshNodeId;
    final modified = row['modified']?.toString() ?? hlc;

    var mask = 0;
    if (pubKey.isNotEmpty) mask |= MeshV2Codec._userHasKey;
    if (deleted) mask |= MeshV2Codec._userIsDeleted;
    if (nodeId != meshNodeId) mask |= MeshV2Codec._userNodeDiffers;
    if (modified != hlc) mask |= MeshV2Codec._userModifiedDiffers;

    writeByte(mask);
    writeId(meshNodeId);
    writeString(displayName);
    writeInt64(ts);
    if ((mask & MeshV2Codec._userNodeDiffers) != 0) writeId(nodeId);
    writeHlc(hlc, nodeId);
    if ((mask & MeshV2Codec._userHasKey) != 0) writeString(pubKey);
    if ((mask & MeshV2Codec._userModifiedDiffers) != 0) {
      writeHlc(modified, nodeId);
    }
  }

  void _writeBitmapRow(Map<dynamic, dynamic> row) {
    writeId(row['file_id']?.toString() ?? '');
    writeVarUint(_asInt(row['chunk_index']));
    writeVarUint(_asInt(row['total_chunks']));
    final data = row['chunk_data'];
    final bytes = data is Uint8List
        ? data
        : data is List
        ? Uint8List.fromList(data.cast<int>())
        : Uint8List(0);
    writeBytes(bytes);
    writeByte(_asBool(row['is_deleted']) ? 1 : 0);
    final hlc = row['hlc']?.toString() ?? '';
    writeString(hlc);
    writeId(row['node_id']?.toString() ?? '');
    writeString(row['modified']?.toString() ?? hlc);
  }

  static int _asInt(Object? v) {
    if (v is int) return v;
    if (v is num) return v.toInt();
    return int.tryParse(v?.toString() ?? '') ?? 0;
  }

  static bool _asBool(Object? v) =>
      v == true || v == 1 || v?.toString() == '1';

  static Uint8List? _tryParseUuidBytes(String s) {
    if (s.length != 36) return null;
    if (s.codeUnitAt(8) != 45 ||
        s.codeUnitAt(13) != 45 ||
        s.codeUnitAt(18) != 45 ||
        s.codeUnitAt(23) != 45) {
      return null;
    }
    final out = Uint8List(16);
    var outIdx = 0;
    var i = 0;
    while (i < 36) {
      if (i == 8 || i == 13 || i == 18 || i == 23) {
        i++;
        continue;
      }
      final hi = _hexNibble(s.codeUnitAt(i));
      final lo = _hexNibble(s.codeUnitAt(i + 1));
      if (hi < 0 || lo < 0) return null;
      // Preserve exact casing: only pack strictly lowercase UUIDs so round-trip is lossless.
      out[outIdx++] = (hi << 4) | lo;
      i += 2;
    }
    return out;
  }

  static int _hexNibble(int code) {
    if (code >= 48 && code <= 57) return code - 48; // '0'-'9'
    if (code >= 97 && code <= 102) return code - 87; // 'a'-'f'
    return -1;
  }
}

class _BinReader {
  _BinReader(this._bytes) : _view = ByteData.sublistView(_bytes);

  final Uint8List _bytes;
  final ByteData _view;
  int _offset = 0;

  bool get hasRemaining => _offset < _bytes.length;

  void _require(int n) {
    if (_offset + n > _bytes.length) {
      throw const FormatException('Unexpected end of v2 binary frame');
    }
  }

  String readNodeKey8() {
    _require(8);
    final sb = StringBuffer();
    for (var i = 0; i < 8; i++) {
      sb.write((_bytes[_offset + i] & 0xFF).toRadixString(16).padLeft(2, '0'));
    }
    _offset += 8;
    return sb.toString();
  }

  List<MeshLsaRecord> readLsaList() {
    final count = readVarUint();
    if (count > MeshPayloadLimits.maxPeers) {
      throw const FormatException('Too many LSA records in frame');
    }
    final out = <MeshLsaRecord>[];
    for (var i = 0; i < count; i++) {
      final keyHex = readNodeKey8();
      final nodeId = readId();
      final seq = readVarUint();
      final maxLinks = readByte().clamp(1, 15);
      final flags = readByte();
      final activeCount = readVarUint();
      if (activeCount > 32) {
        throw const FormatException('Too many active keys in LSA');
      }
      final activeKeys = <String>[
        for (var j = 0; j < activeCount; j++) readNodeKey8(),
      ];
      final visCount = readVarUint();
      if (visCount > 64) {
        throw const FormatException('Too many visible candidates in LSA');
      }
      final visible = <MeshLsaCandidate>[
        for (var j = 0; j < visCount; j++)
          MeshLsaCandidate(
            nodeKeyHex: readNodeKey8(),
            signalTier: readByte().clamp(1, 3),
          ),
      ];
      out.add(
        MeshLsaRecord(
          nodeKeyHex: keyHex,
          nodeId: nodeId,
          seq: seq,
          maxLinks: maxLinks,
          flags: flags,
          activeKeys: activeKeys,
          visibleCandidates: visible,
        ),
      );
    }
    return out;
  }

  int readByte() {
    _require(1);
    return _bytes[_offset++];
  }

  int readVarUint() {
    var result = 0;
    var shift = 0;
    while (true) {
      final b = readByte();
      result |= (b & 0x7F) << shift;
      if ((b & 0x80) == 0) return result;
      shift += 7;
      if (shift > 63) throw const FormatException('VarUint overflow');
    }
  }

  int readUint32() {
    _require(4);
    final v = _view.getUint32(_offset, Endian.big);
    _offset += 4;
    return v;
  }

  int readUint64() {
    _require(8);
    final hi = _view.getUint32(_offset, Endian.big);
    final lo = _view.getUint32(_offset + 4, Endian.big);
    _offset += 8;
    return (hi << 32) | lo;
  }

  int readInt64() => readUint64();

  Uint8List readBytes() {
    final len = readVarUint();
    if (len > MeshPayloadLimits.maxDecompressedBytes) {
      throw const FormatException('Byte field exceeds limit');
    }
    _require(len);
    final out = Uint8List.fromList(Uint8List.sublistView(_bytes, _offset, _offset + len));
    _offset += len;
    return out;
  }

  String readString() {
    final len = readVarUint();
    if (len == 0) return '';
    if (len > MeshPayloadLimits.maxFieldBytes) {
      throw const FormatException('String field exceeds limit');
    }
    _require(len);
    final s = utf8.decode(Uint8List.sublistView(_bytes, _offset, _offset + len));
    _offset += len;
    return s;
  }

  String readId() {
    final tag = readByte();
    if (tag == 1) {
      _require(16);
      final uuid = _formatUuidBytes(_bytes, _offset);
      _offset += 16;
      return uuid;
    }
    if (tag == 0) {
      return readString();
    }
    throw FormatException('Invalid ID tag: $tag');
  }

  List<String> readIdList() {
    final count = readVarUint();
    if (count > MeshPayloadLimits.maxPeers) {
      throw const FormatException('ID list exceeds peer limit');
    }
    return [for (var i = 0; i < count; i++) readId()];
  }

  Map<String, String> readVector() {
    final count = readVarUint();
    if (count > MeshPayloadLimits.maxPeers) {
      throw const FormatException('Vector exceeds peer limit');
    }
    final out = <String, String>{};
    for (var i = 0; i < count; i++) {
      final k = readId();
      final v = readString();
      out[k] = v;
    }
    return out;
  }

  Map<String, dynamic> readChangeset() {
    final tableCount = readByte();
    if (tableCount > 8) {
      throw const FormatException('Too many tables in changeset');
    }
    final out = <String, dynamic>{};
    var totalRows = 0;
    for (var t = 0; t < tableCount; t++) {
      final tableId = readByte();
      final rowCount = readVarUint();
      totalRows += rowCount;
      if (totalRows > MeshPayloadLimits.maxRows) {
        throw const FormatException('Too many rows in v2 changeset');
      }
      switch (tableId) {
        case MeshV2Codec._tableMessages:
          out['messages'] = [for (var i = 0; i < rowCount; i++) _readMessageRow()];
        case MeshV2Codec._tableUsers:
          out['users'] = [for (var i = 0; i < rowCount; i++) _readUserRow()];
        case MeshV2Codec._tableBitmapChunks:
          out['bitmap_chunks'] = [
            for (var i = 0; i < rowCount; i++) _readBitmapRow(),
          ];
        default:
          throw FormatException('Unknown table id: $tableId');
      }
    }
    return out;
  }

  String readHlc(String contextNodeId) {
    final tag = readByte();
    if (tag == 1) {
      final micros = readVarUint();
      final counter = readVarUint();
      final iso = DateTime.fromMicrosecondsSinceEpoch(
        micros,
        isUtc: true,
      ).toIso8601String();
      final hex = counter.toRadixString(16).toUpperCase().padLeft(4, '0');
      return '$iso-$hex-$contextNodeId';
    }
    if (tag == 0) {
      return readString();
    }
    throw FormatException('Invalid HLC tag: $tag');
  }

  Map<String, dynamic> _readMessageRow() {
    final mask = readByte();
    final msgId = readId();
    final origin = readId();
    final text = readString();
    final ts = readInt64();
    final nodeId = (mask & MeshV2Codec._msgNodeDiffers) != 0 ? readId() : origin;
    final hlc = readHlc(nodeId);
    final conv = (mask & MeshV2Codec._msgHasConv) != 0 ? readString() : '';
    final recip = (mask & MeshV2Codec._msgHasRecip) != 0 ? readId() : '';
    final enc =
        (mask & MeshV2Codec._msgCustomEncoding) != 0 ? readString() : 'plain';
    final isDeleted = (mask & MeshV2Codec._msgIsDeleted) != 0 ? 1 : 0;
    final modified =
        (mask & MeshV2Codec._msgModifiedDiffers) != 0 ? readHlc(nodeId) : hlc;
    return <String, dynamic>{
      'msg_id': msgId,
      'origin_node_id': origin,
      'text_content': text,
      'timestamp': ts,
      'conversation_id': conv,
      'recipient_node_id': recip,
      'content_encoding': enc,
      'is_deleted': isDeleted,
      'hlc': hlc,
      'node_id': nodeId,
      'modified': modified,
    };
  }

  Map<String, dynamic> _readUserRow() {
    final mask = readByte();
    final meshNodeId = readId();
    final displayName = readString();
    final ts = readInt64();
    final nodeId =
        (mask & MeshV2Codec._userNodeDiffers) != 0 ? readId() : meshNodeId;
    final hlc = readHlc(nodeId);
    final pubKey = (mask & MeshV2Codec._userHasKey) != 0 ? readString() : '';
    final isDeleted = (mask & MeshV2Codec._userIsDeleted) != 0 ? 1 : 0;
    final modified =
        (mask & MeshV2Codec._userModifiedDiffers) != 0 ? readHlc(nodeId) : hlc;
    return <String, dynamic>{
      'mesh_node_id': meshNodeId,
      'display_name': displayName,
      'timestamp': ts,
      'public_key': pubKey,
      'is_deleted': isDeleted,
      'hlc': hlc,
      'node_id': nodeId,
      'modified': modified,
    };
  }

  Map<String, dynamic> _readBitmapRow() {
    final fileId = readId();
    final chunkIndex = readVarUint();
    final totalChunks = readVarUint();
    final chunkData = readBytes();
    final isDeleted = readByte() != 0 ? 1 : 0;
    final hlc = readString();
    final nodeId = readId();
    final modified = readString();
    return <String, dynamic>{
      'file_id': fileId,
      'chunk_index': chunkIndex,
      'total_chunks': totalChunks,
      'chunk_data': chunkData,
      'is_deleted': isDeleted,
      'hlc': hlc,
      'node_id': nodeId,
      'modified': modified,
    };
  }

  static const _hex = '0123456789abcdef';

  static String _formatUuidBytes(Uint8List b, int off) {
    final sb = StringBuffer();
    for (var i = 0; i < 16; i++) {
      if (i == 4 || i == 6 || i == 8 || i == 10) sb.write('-');
      final v = b[off + i];
      sb.write(_hex[(v >> 4) & 0xF]);
      sb.write(_hex[v & 0xF]);
    }
    return sb.toString();
  }
}
