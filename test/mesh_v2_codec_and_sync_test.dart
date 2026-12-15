import 'dart:async';
import 'dart:typed_data';

import 'package:bluetooth_app/models/generated/mesh_data.pb.dart';
import 'package:bluetooth_app/services/database_service.dart';
import 'package:bluetooth_app/services/mesh_v2_codec.dart';
import 'package:bluetooth_app/services/mesh_v2_sync_engine.dart';
import 'package:bluetooth_app/services/mesh_v2_transport.dart';
import 'package:fixnum/fixnum.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite_crdt/sqlite_crdt.dart';

class _InMemoryV2Bus {
  final Map<String, _FakeV2Transport> nodes = {};
  int _linkSeq = 1;

  void connect(String nodeA, String nodeB, {int bearerRank = 2}) {
    final a = nodes[nodeA]!;
    final b = nodes[nodeB]!;
    final linkA = 'link-${_linkSeq++}';
    final linkB = 'link-${_linkSeq++}';
    a._wire[linkA] = (peer: b, remoteLinkId: linkB);
    b._wire[linkB] = (peer: a, remoteLinkId: linkA);
    a._emit(
      V2LinkUpEvent(
        linkId: linkA,
        macAddress: 'AA:BB:CC:00:00:${_linkSeq.toRadixString(16).padLeft(2, '0')}',
        bearer: bearerRank == 2 ? 'ble_l2cap' : 'ble_gatt',
        bearerRank: bearerRank,
        isOutbound: true,
        mtu: 517,
        txPhy: 2,
        rxPhy: 2,
      ),
    );
    b._emit(
      V2LinkUpEvent(
        linkId: linkB,
        macAddress: 'AA:BB:CC:00:01:${_linkSeq.toRadixString(16).padLeft(2, '0')}',
        bearer: bearerRank == 2 ? 'ble_l2cap' : 'ble_gatt',
        bearerRank: bearerRank,
        isOutbound: false,
        mtu: 517,
        txPhy: 2,
        rxPhy: 2,
      ),
    );
  }
}

class _FakeV2Transport implements MeshV2TransportClient {
  _FakeV2Transport(this.nodeId, this.nodeKeyHex);

  final String nodeId;
  final String nodeKeyHex;
  final StreamController<V2TransportEvent> _ctrl =
      StreamController<V2TransportEvent>.broadcast();
  final Map<String, ({_FakeV2Transport peer, String remoteLinkId})> _wire = {};
  final Map<String, String> _peerToLink = {};
  final Map<String, String> _linkToPeer = {};

  void _emit(V2TransportEvent e) {
    if (!_ctrl.isClosed) _ctrl.add(e);
  }

  @override
  Stream<V2TransportEvent> get events => _ctrl.stream;

  @override
  Future<V2TransportCapabilities> startTransport({
    required String nodeId,
    required Uint8List dbHashBytes,
  }) async => V2TransportCapabilities(
    ownAddress: '02:00:00:00:00:00',
    nodeKeyHex: nodeKeyHex,
    l2capPsm: 0x0081,
    supports2mPhy: true,
    supportsL2capCoc: true,
    recommendedMaxLinks: 4,
    sdkInt: 35,
  );

  @override
  Future<void> resetTransport() async {
    _wire.clear();
    _peerToLink.clear();
    _linkToPeer.clear();
  }

  @override
  Future<void> updateAdvertiserHash(Uint8List dbHashBytes) async {}

  @override
  Future<bool> connectPeer({
    required String macAddress,
    required String peerNodeKeyHex,
    required int l2capPsm,
    required int bearerRank,
  }) async => false;

  @override
  Future<bool> bindLinkPeer({
    required String linkId,
    required String peerNodeId,
  }) async {
    _peerToLink[peerNodeId] = linkId;
    _linkToPeer[linkId] = peerNodeId;
    return true;
  }

  @override
  Future<bool> disconnectPeer({
    String? linkId,
    String? peerNodeId,
    String reason = 'topology_reconfig',
  }) async {
    final lid = linkId ?? (peerNodeId != null ? _peerToLink[peerNodeId] : null);
    if (lid == null) return false;
    final wire = _wire.remove(lid);
    final pid = _linkToPeer.remove(lid) ?? peerNodeId ?? '';
    if (pid.isNotEmpty) _peerToLink.remove(pid);
    if (wire != null) {
      wire.peer._wire.remove(wire.remoteLinkId);
      final backPid = wire.peer._linkToPeer.remove(wire.remoteLinkId) ?? '';
      if (backPid.isNotEmpty) wire.peer._peerToLink.remove(backPid);
      wire.peer._emit(
        V2LinkDownEvent(
          linkId: wire.remoteLinkId,
          peerNodeId: backPid,
          macAddress: 'AA:BB:CC:DD:EE:FF',
          bearer: 'ble_gatt',
          reason: reason,
        ),
      );
    }
    _emit(
      V2LinkDownEvent(
        linkId: lid,
        peerNodeId: pid,
        macAddress: 'AA:BB:CC:DD:EE:FF',
        bearer: 'ble_gatt',
        reason: reason,
      ),
    );
    return true;
  }

  @override
  Future<bool> sendFrame({
    String? linkId,
    String? peerNodeId,
    required Uint8List payload,
    bool highPriority = false,
  }) async {
    final id = linkId ?? (peerNodeId != null ? _peerToLink[peerNodeId] : null);
    if (id == null) return false;
    final endpoint = _wire[id];
    if (endpoint == null) return false;
    Future<void>.microtask(() {
      endpoint.peer._emit(
        V2FrameEvent(
          linkId: endpoint.remoteLinkId,
          peerNodeId: endpoint.peer._linkToPeer[endpoint.remoteLinkId] ?? '',
          macAddress: 'AA:BB:CC:DD:EE:FF',
          bearer: 'ble_l2cap',
          payload: Uint8List.fromList(payload),
        ),
      );
    });
    return true;
  }

  @override
  Future<List<String>> broadcastFrame({
    required Uint8List payload,
    Set<String> excludePeerIds = const <String>{},
    bool highPriority = true,
  }) async {
    final sent = <String>[];
    for (final entry in _peerToLink.entries) {
      if (excludePeerIds.contains(entry.key)) continue;
      if (await sendFrame(
        linkId: entry.value,
        payload: payload,
        highPriority: highPriority,
      )) {
        sent.add(entry.key);
      }
    }
    return sent;
  }

  @override
  Future<Map<String, dynamic>> getTransportStats() async => const {};

  @override
  Future<Map<String, dynamic>> runLinkBenchmark({
    required String peerNodeId,
    int pingCount = 20,
    int bulkBytes = 128 * 1024,
  }) async => const {'ok': true};

  @override
  Future<void> startForegroundService() async {}

  @override
  Future<void> stopForegroundService() async {}

  @override
  Future<void> setForegroundServiceActive(bool active) async {}

  @override
  Future<bool> forceToggleBluetooth() async => false;

  Future<void> close() async => _ctrl.close();
}

void main() {
  test('MeshV2Codec packs single live UUID message under 150 bytes raw', () {
    const msgId = '5ed3e27e-32f6-4647-b01e-062a91b8cdd2';
    const nodeId = '9edffa30-b9dc-44d1-8035-f6c9995f32ac';
    const hlc = '2026-12-15T18:30:00.000Z-0000-$nodeId';
    final row = <String, dynamic>{
      'msg_id': msgId,
      'origin_node_id': nodeId,
      'text_content': 'Hello Meshenger v2 ultra-low-latency!',
      'timestamp': 1797359400000,
      'conversation_id': '',
      'recipient_node_id': '',
      'content_encoding': 'plain',
      'is_deleted': 0,
      'hlc': hlc,
      'node_id': nodeId,
      'modified': hlc,
    };

    final encoded = MeshV2Codec.encodeLivePush(
      batchId: 7,
      changeset: {'messages': [row]},
    );
    expect(encoded.length, lessThan(150));
    expect(encoded[1] & MeshV2Codec.flagCompressed, equals(0));

    final decoded = MeshV2Codec.decodeFrame(encoded) as V2LivePushFrame;
    expect(decoded.batchId, equals(7));
    final outRow = (decoded.changeset['messages'] as List).single as Map;
    expect(outRow['msg_id'], equals(msgId));
    expect(outRow['origin_node_id'], equals(nodeId));
    expect(outRow['text_content'], equals(row['text_content']));
    expect(outRow['hlc'], equals(hlc));
    expect(outRow['node_id'], equals(nodeId));
    expect(outRow['modified'], equals(hlc));
  });

  test('MeshV2Codec compresses bulk batches and rejects invalid frames', () {
    final rows = [
      for (var i = 0; i < 100; i++)
        <String, dynamic>{
          'msg_id': '00000000-0000-4000-8000-${i.toString().padLeft(12, '0')}',
          'origin_node_id': '9edffa30-b9dc-44d1-8035-f6c9995f32ac',
          'text_content': 'Bulk catchup message number $i with repeated text',
          'timestamp': 1797359400000 + i,
          'conversation_id': '',
          'recipient_node_id': '',
          'content_encoding': 'plain',
          'is_deleted': 0,
          'hlc':
              '2026-12-15T18:30:${(i % 60).toString().padLeft(2, '0')}.000Z-0000-9edffa30-b9dc-44d1-8035-f6c9995f32ac',
          'node_id': '9edffa30-b9dc-44d1-8035-f6c9995f32ac',
          'modified':
              '2026-12-15T18:30:${(i % 60).toString().padLeft(2, '0')}.000Z-0000-9edffa30-b9dc-44d1-8035-f6c9995f32ac',
        },
    ];
    final encoded = MeshV2Codec.encodeBulkBatch(
      batchId: 99,
      isRepair: true,
      hasMore: false,
      changeset: {'messages': rows},
    );
    expect(encoded[1] & MeshV2Codec.flagCompressed, isNonZero);
    // 100 full messages should compress to well under 4 KiB!
    expect(encoded.length, lessThan(4096));

    final decoded = MeshV2Codec.decodeFrame(encoded) as V2BulkBatchFrame;
    expect(decoded.batchId, equals(99));
    expect(decoded.isRepair, isTrue);
    expect((decoded.changeset['messages'] as List).length, equals(100));

    expect(() => MeshV2Codec.decodeFrame(Uint8List(1)), throwsFormatException);
    expect(
      () => MeshV2Codec.decodeFrame(Uint8List.fromList([0xFF, 0x00])),
      throwsFormatException,
    );
  });

  test('MeshV2SyncEngine relays 2-hop live messages and heals scattered gaps', () async {
    final dbA = DatabaseService.forTesting(
      await SqliteCrdt.openInMemory(singleInstance: false),
    );
    final dbB = DatabaseService.forTesting(
      await SqliteCrdt.openInMemory(singleInstance: false),
    );
    final dbC = DatabaseService.forTesting(
      await SqliteCrdt.openInMemory(singleInstance: false),
    );
    await dbA.init();
    await dbB.init();
    await dbC.init();

    const idA = '11111111-1111-4111-8111-111111111111';
    const idB = '22222222-2222-4222-8222-222222222222';
    const idC = '33333333-3333-4333-8333-333333333333';

    // Pre-seed 50 messages on A only before connecting A--B--C (no A--C direct link).
    for (var i = 0; i < 50; i++) {
      await dbA.upsertTextMessage(
        TextMessage(
          msgId: '00000000-0000-4000-8000-${i.toString().padLeft(12, '0')}',
          originNodeId: idA,
          textContent: 'Preseed #$i',
          timestamp: Int64(1700000000000 + i),
        ),
      );
    }

    final bus = _InMemoryV2Bus();
    final tA = _FakeV2Transport(idA, 'aaaaaaaaaaaaaaaa');
    final tB = _FakeV2Transport(idB, 'bbbbbbbbbbbbbbbb');
    final tC = _FakeV2Transport(idC, 'cccccccccccccccc');
    bus.nodes[idA] = tA;
    bus.nodes[idB] = tB;
    bus.nodes[idC] = tC;

    final relayedFromA = <String>[];
    final engineA = MeshV2SyncEngine(
      transport: tA,
      getDatabase: () async => dbA,
      onMessagesRelayed: (_, ids) => relayedFromA.addAll(ids),
    );
    final engineB = MeshV2SyncEngine(
      transport: tB,
      getDatabase: () async => dbB,
    );
    final engineC = MeshV2SyncEngine(
      transport: tC,
      getDatabase: () async => dbC,
    );

    await engineA.start(idA);
    await engineB.start(idB);
    await engineC.start(idC);

    // Connect chain topology: A -- B -- C (2-hop!)
    bus.connect(idA, idB, bearerRank: 2);
    bus.connect(idB, idC, bearerRank: 1);

    // Wait briefly for initial HELLO + BULK_BATCH catch-up across both hops.
    for (var tick = 0; tick < 40; tick++) {
      await Future<void>.delayed(const Duration(milliseconds: 25));
      if ((await dbC.fetchTextMessages()).length == 50) break;
    }
    expect((await dbB.fetchTextMessages()).length, equals(50));
    expect((await dbC.fetchTextMessages()).length, equals(50));

    // Now write a live message on A via zero-query row hook and verify instant 2-hop relay to C!
    final liveRow = await dbA.upsertTextMessageWithRow(
      TextMessage(
        msgId: '99999999-9999-4999-8999-999999999999',
        originNodeId: idA,
        textContent: 'Instant 2-hop live ping!',
        timestamp: Int64(1700000099999),
      ),
    );
    engineA.onLocalRowWritten('messages', liveRow);

    for (var tick = 0; tick < 40; tick++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
      final msgsC = await dbC.fetchTextMessages();
      if (msgsC.any((m) => m.msgId == '99999999-9999-4999-8999-999999999999')) {
        break;
      }
    }
    final finalC = await dbC.fetchTextMessages();
    expect(finalC.length, equals(51));
    expect(
      finalC.any((m) => m.textContent == 'Instant 2-hop live ping!'),
      isTrue,
    );
    expect(relayedFromA, contains('99999999-9999-4999-8999-999999999999'));
    final aCs = await dbA.getSyncChangeset(null);
    final cCs = await dbC.getSyncChangeset(null);
    final aHlcs = {
      for (final r in (aCs['messages'] as List))
        (r as Map)['msg_id'].toString(): '${r['hlc']} | node=${r['node_id']}',
    };
    final cHlcs = {
      for (final r in (cCs['messages'] as List))
        (r as Map)['msg_id'].toString(): '${r['hlc']} | node=${r['node_id']}',
    };
    final diffs = <String>[
      for (final k in {...aHlcs.keys, ...cHlcs.keys})
        if (aHlcs[k] != cHlcs[k]) '$k: A=${aHlcs[k]} vs C=${cHlcs[k]}',
    ];
    expect(diffs, isEmpty);
    expect(await dbA.getDatabaseHash(), equals(await dbC.getDatabaseHash()));

    await engineA.stop();
    await engineB.stop();
    await engineC.stop();
    await tA.close();
    await tB.close();
    await tC.close();
    await dbA.dispose();
    await dbB.dispose();
    await dbC.dispose();
  });
}
