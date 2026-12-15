import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:bluetooth_app/constants/ble_constants.dart';
import 'package:bluetooth_app/models/generated/mesh_data.pb.dart';
import 'package:bluetooth_app/services/database_service.dart';
import 'package:bluetooth_app/services/mesh_topology_solver.dart';
import 'package:bluetooth_app/services/mesh_v2_codec.dart';
import 'package:bluetooth_app/services/mesh_v2_sync_engine.dart';
import 'package:bluetooth_app/services/mesh_v2_transport.dart';
import 'package:bluetooth_app/services/native_ble_radio.dart';
import 'package:cryptography/cryptography.dart';
import 'package:fixnum/fixnum.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite_crdt/sqlite_crdt.dart';

String _hexKey(int index) =>
    index.toRadixString(16).padLeft(16, '0');

Future<String> _sha256NodeKey(String nodeId) async {
  final digest = await Sha256().hash(utf8.encode(nodeId));
  final sb = StringBuffer();
  for (var i = 0; i < 8; i++) {
    sb.write((digest.bytes[i] & 0xFF).toRadixString(16).padLeft(2, '0'));
  }
  return sb.toString();
}

Uint8List _buildMsh2Payload({
  required String nodeKeyHex,
  required int dbHash64,
  required int l2capPsm,
  required int caps,
}) {
  final out = Uint8List(23);
  out[0] = 0x4D; // M
  out[1] = 0x53; // S
  out[2] = 0x48; // H
  out[3] = 0x32; // 2
  for (var i = 0; i < 8; i++) {
    out[4 + i] = int.parse(nodeKeyHex.substring(i * 2, i * 2 + 2), radix: 16);
  }
  final bd = ByteData.sublistView(out);
  bd.setUint32(12, (dbHash64 >> 32) & 0xFFFFFFFF, Endian.big);
  bd.setUint32(16, dbHash64 & 0xFFFFFFFF, Endian.big);
  bd.setUint16(20, l2capPsm, Endian.big);
  out[22] = caps & 0xFF;
  return out;
}

bool _isGraphConnected(Set<String> nodes, Set<MeshEdge> edges) {
  if (nodes.length <= 1) return true;
  final adj = <String, List<String>>{};
  for (final e in edges) {
    adj.putIfAbsent(e.a, () => <String>[]).add(e.b);
    adj.putIfAbsent(e.b, () => <String>[]).add(e.a);
  }
  final start = nodes.first;
  final visited = <String>{start};
  final q = Queue<String>()..add(start);
  while (q.isNotEmpty) {
    final cur = q.removeFirst();
    for (final nxt in adj[cur] ?? const <String>[]) {
      if (visited.add(nxt)) q.addLast(nxt);
    }
  }
  return visited.length == nodes.length;
}

class _SimMeshBus {
  final Map<String, _SimTransport> byKey = <String, _SimTransport>{};
  final Map<String, _SimTransport> byMac = <String, _SimTransport>{};
  int _linkSeq = 1;

  void register(_SimTransport t) {
    byKey[t.nodeKeyHex] = t;
    byMac[t.macAddress] = t;
  }

  void unregister(String nodeKeyHex) {
    final t = byKey.remove(nodeKeyHex);
    if (t != null) {
      byMac.remove(t.macAddress);
      t.killAllLinks();
    }
  }

  bool dial(_SimTransport src, String targetMac, String targetKey) {
    final dst = byKey[targetKey] ?? byMac[targetMac];
    if (dst == null || dst == src || dst.killed || src.killed) return false;
    // Skip if already linked.
    for (final w in src._wire.values) {
      if (w.peer == dst) return true;
    }
    final linkA = 'sim-${_linkSeq++}';
    final linkB = 'sim-${_linkSeq++}';
    src._wire[linkA] = (peer: dst, remoteLinkId: linkB);
    dst._wire[linkB] = (peer: src, remoteLinkId: linkA);
    src._emit(
      V2LinkUpEvent(
        linkId: linkA,
        macAddress: dst.macAddress,
        bearer: 'ble_gatt',
        bearerRank: MeshV2Advert.bearerGatt,
        isOutbound: true,
        mtu: 517,
        txPhy: 2,
        rxPhy: 2,
      ),
    );
    dst._emit(
      V2LinkUpEvent(
        linkId: linkB,
        macAddress: src.macAddress,
        bearer: 'ble_gatt',
        bearerRank: MeshV2Advert.bearerGatt,
        isOutbound: false,
        mtu: 517,
        txPhy: 2,
        rxPhy: 2,
      ),
    );
    return true;
  }

  Set<MeshEdge> activeEdgeSet(Iterable<String> aliveKeys) {
    final alive = aliveKeys.toSet();
    final out = <MeshEdge>{};
    for (final key in alive) {
      final t = byKey[key];
      if (t == null) continue;
      for (final w in t._wire.values) {
        if (alive.contains(w.peer.nodeKeyHex)) {
          out.add(MeshEdge(key, w.peer.nodeKeyHex));
        }
      }
    }
    return out;
  }
}

class _SimTransport implements MeshV2TransportClient {
  _SimTransport({
    required this.bus,
    required this.nodeId,
    required this.nodeKeyHex,
    required this.macAddress,
    required this.maxLinks,
    this.supports2mPhy = true,
    this.supportsL2capCoc = true,
  });

  final _SimMeshBus bus;
  final String nodeId;
  final String nodeKeyHex;
  final String macAddress;
  final int maxLinks;
  final bool supports2mPhy;
  final bool supportsL2capCoc;
  bool killed = false;

  final StreamController<V2TransportEvent> _ctrl =
      StreamController<V2TransportEvent>.broadcast();
  final Map<String, ({_SimTransport peer, String remoteLinkId})> _wire = {};
  final Map<String, String> _peerToLink = {};
  final Map<String, String> _linkToPeer = {};

  void _emit(V2TransportEvent e) {
    if (!_ctrl.isClosed && !killed) _ctrl.add(e);
  }

  void killAllLinks() {
    killed = true;
    for (final entry in _wire.entries.toList()) {
      final peer = entry.value.peer;
      final remoteLid = entry.value.remoteLinkId;
      peer._wire.remove(remoteLid);
      final backPid = peer._linkToPeer.remove(remoteLid) ?? '';
      if (backPid.isNotEmpty) peer._peerToLink.remove(backPid);
      peer._emit(
        V2LinkDownEvent(
          linkId: remoteLid,
          peerNodeId: backPid,
          macAddress: macAddress,
          bearer: 'ble_gatt',
          reason: 'peer_departed',
        ),
      );
    }
    _wire.clear();
    _peerToLink.clear();
    _linkToPeer.clear();
  }

  @override
  Stream<V2TransportEvent> get events => _ctrl.stream;

  @override
  Future<V2TransportCapabilities> startTransport({
    required String nodeId,
    required Uint8List dbHashBytes,
  }) async => V2TransportCapabilities(
    ownAddress: macAddress,
    nodeKeyHex: nodeKeyHex,
    l2capPsm: supportsL2capCoc ? 0x0081 : 0,
    supports2mPhy: supports2mPhy,
    supportsL2capCoc: supportsL2capCoc,
    recommendedMaxLinks: maxLinks,
    sdkInt: supportsL2capCoc ? 35 : 26,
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
  }) async => bus.dial(this, macAddress, peerNodeKeyHex);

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
    final w = _wire.remove(lid);
    final pid = _linkToPeer.remove(lid) ?? peerNodeId ?? '';
    if (pid.isNotEmpty) _peerToLink.remove(pid);
    if (w != null) {
      w.peer._wire.remove(w.remoteLinkId);
      final backPid = w.peer._linkToPeer.remove(w.remoteLinkId) ?? '';
      if (backPid.isNotEmpty) w.peer._peerToLink.remove(backPid);
      w.peer._emit(
        V2LinkDownEvent(
          linkId: w.remoteLinkId,
          peerNodeId: backPid,
          macAddress: macAddress,
          bearer: 'ble_gatt',
          reason: reason,
        ),
      );
    }
    _emit(
      V2LinkDownEvent(
        linkId: lid,
        peerNodeId: pid,
        macAddress: w?.peer.macAddress ?? '00:00:00:00:00:00',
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
    if (killed) return false;
    final lid = linkId ?? (peerNodeId != null ? _peerToLink[peerNodeId] : null);
    if (lid == null) return false;
    final w = _wire[lid];
    if (w == null || w.peer.killed) return false;
    final copy = Uint8List.fromList(payload);
    scheduleMicrotask(() {
      w.peer._emit(
        V2FrameEvent(
          linkId: w.remoteLinkId,
          peerNodeId: w.peer._linkToPeer[w.remoteLinkId] ?? '',
          macAddress: macAddress,
          bearer: 'ble_gatt',
          payload: copy,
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
    for (final entry in _peerToLink.entries.toList()) {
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
  Future<bool> forceToggleBluetooth() async => true;

  void dispose() => _ctrl.close();
}

void main() {
  test(
    'MeshTopologySolver is bit-for-bit identical across all 12 nodes with mixed legacy capacities',
    () {
      // 9 modern 2M PHY phones (capacity=4) + 3 older BLE 4.2 constrained phones (capacity=2).
      final keys = [for (var i = 1; i <= 12; i++) _hexKey(i * 101 + 7)];
      final rng = Random(2026);
      final baseLsas = <String, MeshLsaRecord>{};
      for (var i = 0; i < keys.length; i++) {
        final isLegacy = i >= 9;
        final cands = <MeshLsaCandidate>[
          for (var j = 0; j < keys.length; j++)
            if (j != i)
              MeshLsaCandidate(
                nodeKeyHex: keys[j],
                signalTier: (i + j) % 3 == 0 ? 3 : 2,
              ),
        ];
        baseLsas[keys[i]] = MeshLsaRecord(
          nodeKeyHex: keys[i],
          nodeId: 'node-$i',
          seq: 1,
          maxLinks: isLegacy ? 2 : 4,
          flags: isLegacy
              ? MeshLsaRecord.flagConstrained
              : (MeshLsaRecord.flag2mPhy | MeshLsaRecord.flagModernBle),
          activeKeys: const <String>[],
          visibleCandidates: cands,
        );
      }

      Set<MeshEdge>? referenceTarget;
      for (final viewer in keys) {
        // Randomly shuffle LSA map insertion order on every node to verify zero order bias.
        final shuffledEntries = baseLsas.entries.toList()..shuffle(rng);
        final shuffledMap = Map<String, MeshLsaRecord>.fromEntries(
          shuffledEntries,
        );
        final plan = MeshTopologySolver.solve(
          localNodeKeyHex: viewer,
          lsas: shuffledMap,
        );
        expect(plan.isTargetConnected, isTrue);
        if (referenceTarget == null) {
          referenceTarget = plan.targetEdges;
        } else {
          expect(plan.targetEdges, equals(referenceTarget));
        }
      }

      final edges = referenceTarget!;
      final deg = <String, int>{for (final k in keys) k: 0};
      for (final e in edges) {
        deg[e.a] = deg[e.a]! + 1;
        deg[e.b] = deg[e.b]! + 1;
      }

      // Every constrained legacy device gets exactly 2 redundant links (never overloaded!).
      for (var i = 9; i < 12; i++) {
        expect(deg[keys[i]], equals(2), reason: 'legacy node $i degree');
      }
      // Every modern device stays within cap=4.
      for (var i = 0; i < 9; i++) {
        expect(deg[keys[i]]!, lessThanOrEqualTo(4));
        expect(deg[keys[i]]!, greaterThanOrEqualTo(2));
      }

      // Verify 2-edge connectivity: dropping ANY single edge leaves all 12 nodes connected!
      final nodeSet = keys.toSet();
      expect(_isGraphConnected(nodeSet, edges), isTrue);
      for (final e in edges) {
        final without = Set<MeshEdge>.from(edges)..remove(e);
        expect(
          _isGraphConnected(nodeSet, without),
          isTrue,
          reason: 'mesh stayed connected after removing $e',
        );
      }
    },
  );

  test('MeshTopologySolver preserves exact full clique for 3 and 5 devices', () {
    for (final n in [3, 5]) {
      final keys = [for (var i = 1; i <= n; i++) _hexKey(i * 17)];
      final lsas = <String, MeshLsaRecord>{
        for (final u in keys)
          u: MeshLsaRecord(
            nodeKeyHex: u,
            nodeId: 'id-$u',
            seq: 1,
            maxLinks: u == keys.last && n == 3 ? 3 : 4,
            flags: MeshLsaRecord.flag2mPhy | MeshLsaRecord.flagModernBle,
            activeKeys: const <String>[],
            visibleCandidates: [
              for (final v in keys)
                if (v != u) MeshLsaCandidate(nodeKeyHex: v, signalTier: 3),
            ],
          ),
      };
      final plan = MeshTopologySolver.solve(localNodeKeyHex: keys.first, lsas: lsas);
      expect(plan.targetEdges.length, equals(n * (n - 1) ~/ 2));
      expect(plan.targetDiameter, equals(1));
    }
  });

  test('MeshTopologySolver handles 20-node multi-room clustered topology cleanly', () {
    // 4 rooms of 5 phones each; adjacent rooms share weak/medium hallway bridges.
    final keys = [for (var i = 0; i < 20; i++) _hexKey(1000 + i * 37)];
    final lsas = <String, MeshLsaRecord>{};
    for (var i = 0; i < 20; i++) {
      final room = i ~/ 5;
      final cands = <MeshLsaCandidate>[];
      for (var j = 0; j < 20; j++) {
        if (i == j) continue;
        final otherRoom = j ~/ 5;
        if (room == otherRoom) {
          cands.add(MeshLsaCandidate(nodeKeyHex: keys[j], signalTier: 3));
        } else if ((room - otherRoom).abs() == 1 && (i % 5) <= 1 && (j % 5) <= 1) {
          cands.add(MeshLsaCandidate(nodeKeyHex: keys[j], signalTier: 1));
        }
      }
      lsas[keys[i]] = MeshLsaRecord(
        nodeKeyHex: keys[i],
        nodeId: 'room-$room-node-$i',
        seq: 1,
        maxLinks: 4,
        flags: MeshLsaRecord.flag2mPhy | MeshLsaRecord.flagModernBle,
        activeKeys: const <String>[],
        visibleCandidates: cands,
      );
    }

    final plan0 = MeshTopologySolver.solve(localNodeKeyHex: keys[0], lsas: lsas);
    final plan19 = MeshTopologySolver.solve(localNodeKeyHex: keys[19], lsas: lsas);
    expect(plan0.targetEdges, equals(plan19.targetEdges));
    expect(plan0.isTargetConnected, isTrue);
    expect(_isGraphConnected(keys.toSet(), plan0.targetEdges), isTrue);

    final deg = <String, int>{for (final k in keys) k: 0};
    for (final e in plan0.targetEdges) {
      deg[e.a] = deg[e.a]! + 1;
      deg[e.b] = deg[e.b]! + 1;
    }
    for (final d in deg.values) {
      expect(d, lessThanOrEqualTo(4));
      expect(d, greaterThanOrEqualTo(2));
    }
  });

  test('RSSI tiering hysteresis resists jitter and balanced election splits evenly', () {
    // Entering strong at -64, stays strong down to -71, drops to medium at -72.
    expect(MeshTopologySolver.quantizeRssiWithHysteresis(-64, null), equals(3));
    expect(MeshTopologySolver.quantizeRssiWithHysteresis(-70, 3), equals(3));
    expect(MeshTopologySolver.quantizeRssiWithHysteresis(-72, 3), equals(2));
    // Stays medium up to -66, jumps back to strong at -65.
    expect(MeshTopologySolver.quantizeRssiWithHysteresis(-66, 2), equals(2));
    expect(MeshTopologySolver.quantizeRssiWithHysteresis(-65, 2), equals(3));

    // Verify pairwise balanced initiator election across 12 nodes.
    final keys = [for (var i = 1; i <= 12; i++) _hexKey(i * 997)];
    final outboundCounts = <String, int>{for (final k in keys) k: 0};
    for (var i = 0; i < keys.length; i++) {
      for (var j = i + 1; j < keys.length; j++) {
        final aInit = MeshV2Advert.shouldInitiate(
          localNodeKeyHex: keys[i],
          remoteNodeKeyHex: keys[j],
          localSupportsL2cap: true,
          remoteSupportsL2cap: true,
        );
        final bInit = MeshV2Advert.shouldInitiate(
          localNodeKeyHex: keys[j],
          remoteNodeKeyHex: keys[i],
          localSupportsL2cap: true,
          remoteSupportsL2cap: true,
        );
        expect(aInit != bInit, isTrue);
        if (aInit) {
          outboundCounts[keys[i]] = outboundCounts[keys[i]]! + 1;
        } else {
          outboundCounts[keys[j]] = outboundCounts[keys[j]]! + 1;
        }
      }
    }
    // No node should be stuck initiating all 11 or 0 connections.
    for (final count in outboundCounts.values) {
      expect(count, greaterThanOrEqualTo(2));
      expect(count, lessThanOrEqualTo(9));
    }
  });

  test('MeshV2Codec round-trips LSA tables in HELLO and GOSSIP frames', () {
    final lsas = [
      for (var i = 1; i <= 10; i++)
        MeshLsaRecord(
          nodeKeyHex: _hexKey(i * 13),
          nodeId: '00000000-0000-4000-8000-${i.toString().padLeft(12, '0')}',
          seq: i * 3,
          maxLinks: i == 10 ? 2 : 4,
          flags: i == 10
              ? MeshLsaRecord.flagConstrained
              : (MeshLsaRecord.flag2mPhy | MeshLsaRecord.flagModernBle),
          activeKeys: [_hexKey(((i % 10) + 1) * 13)],
          visibleCandidates: [
            MeshLsaCandidate(
              nodeKeyHex: _hexKey((((i + 1) % 10) + 1) * 13),
              signalTier: 3,
            ),
          ],
        ),
    ];

    final gossipBytes = MeshV2Codec.encodeGossip(
      dbHash64: 0x123456789ABCDEF0,
      deepHash64: 0,
      neighbors: const ['00000000-0000-4000-8000-000000000002'],
      peerHashes: const {},
      lsas: lsas,
    );
    final decoded = MeshV2Codec.decodeFrame(gossipBytes) as V2GossipFrame;
    expect(decoded.lsas.length, equals(10));
    expect(decoded.lsas.last.maxLinks, equals(2));
    expect(decoded.lsas.last.isConstrained, isTrue);
    expect(decoded.lsas.first.activeKeys, equals([_hexKey(26)]));
    expect(decoded.lsas.first.visibleCandidates.first.signalTier, equals(3));
  });

  test(
    '8-node live MeshV2SyncEngine smoothly reconfigures on join & leave without partitions',
    () async {
      final bus = _SimMeshBus();
      final dbs = <DatabaseService>[];
      final transports = <_SimTransport>[];
      final engines = <MeshV2SyncEngine>[];
      final nodeIds = <String>[];
      final nodeKeys = <String>[];

      Future<int> createAndStartNode(int idx, {required int maxLinks}) async {
        final id =
            '00000000-0000-4000-8000-${(idx + 1).toString().padLeft(12, '0')}';
        final key = await _sha256NodeKey(id);
        final crdt = await SqliteCrdt.openInMemory(
          version: 1,
          onCreate: (db, version) async {},
        );
        final db = DatabaseService.forTesting(crdt);
        await db.init();
        final t = _SimTransport(
          bus: bus,
          nodeId: id,
          nodeKeyHex: key,
          macAddress: 'AA:00:00:00:00:${(idx + 1).toRadixString(16).padLeft(2, '0')}',
          maxLinks: maxLinks,
          supports2mPhy: maxLinks > 2,
          supportsL2capCoc: maxLinks > 2,
        );
        bus.register(t);
        final eng = MeshV2SyncEngine(
          transport: t,
          getDatabase: () async => db,
          reconfigDropGrace: const Duration(milliseconds: 50),
          maxLinksOverride: maxLinks,
        );
        await eng.start(id);
        dbs.add(db);
        transports.add(t);
        engines.add(eng);
        nodeIds.add(id);
        nodeKeys.add(key);
        return idx;
      }

      Future<void> pumpScans(List<int> aliveIndices, {int rounds = 3}) async {
        final now = DateTime.now();
        for (var r = 0; r < rounds; r++) {
          for (final i in aliveIndices) {
            final results = <MeshScanResult>[];
            for (final j in aliveIndices) {
              if (i == j) continue;
              final t = transports[j];
              var caps = 0;
              if (t.supports2mPhy) caps |= MeshV2Advert.cap2mPhy;
              if (t.supportsL2capCoc) caps |= MeshV2Advert.capL2capCoc;
              if (t.maxLinks <= 2) caps |= MeshV2Advert.capConstrained;
              results.add(
                MeshScanResult(
                  macAddress: t.macAddress,
                  rssi: -55 - ((i + j) % 5),
                  seenAt: now,
                  serviceUuids: const [meshServiceUuid],
                  manufacturerData: {
                    meshManufacturerId: _buildMsh2Payload(
                      nodeKeyHex: nodeKeys[j],
                      dbHash64: 1,
                      l2capPsm: t.supportsL2capCoc ? 0x0081 : 0,
                      caps: caps,
                    ),
                  },
                ),
              );
            }
            engines[i].injectScanResultsForTesting(results);
          }
          await Future<void>.delayed(const Duration(milliseconds: 80));
          for (final i in aliveIndices) {
            await engines[i].reconcileTopologyNow();
          }
          await Future<void>.delayed(const Duration(milliseconds: 80));
        }
      }

      try {
        // --- Phase A: 7 nodes boot (6 modern cap=3 + 1 constrained legacy cap=2) ---
        final initialAlive = <int>[];
        for (var i = 0; i < 7; i++) {
          await createAndStartNode(i, maxLinks: i == 6 ? 2 : 3);
          initialAlive.add(i);
        }
        await pumpScans(initialAlive, rounds: 5);

        final aliveKeysA = [for (final i in initialAlive) nodeKeys[i]];
        final activeA = bus.activeEdgeSet(aliveKeysA);
        expect(_isGraphConnected(aliveKeysA.toSet(), activeA), isTrue);

        // All 7 nodes must compute the exact same deterministic target overlay!
        final target0A = engines[0].currentTopologyPlan!.targetEdges;
        for (final i in initialAlive) {
          expect(engines[i].currentTopologyPlan!.targetEdges, equals(target0A));
          expect(
            engines[i].activeLinkCount,
            lessThanOrEqualTo(transports[i].maxLinks),
            reason: 'Node $i respected hardware maxLinks=${transports[i].maxLinks}',
          );
        }

        // Send a live message from Node 0 -> verify multi-hop delivery to ALL 7 nodes!
        final msg1 = TextMessage()
          ..msgId = '11111111-1111-4000-8000-000000000001'
          ..originNodeId = nodeIds[0]
          ..textContent = 'hello-7-node-mesh'
          ..timestamp = Int64(1700000001000);
        final row1 = await dbs[0].upsertTextMessageWithRow(msg1);
        engines[0].onLocalRowWritten('messages', row1);
        await Future<void>.delayed(const Duration(milliseconds: 200));

        for (final i in initialAlive) {
          final msgs = await dbs[i].fetchTextMessages();
          expect(
            msgs.any((m) => m.msgId == msg1.msgId),
            isTrue,
            reason: 'Node $i received msg1 over bounded-degree overlay',
          );
        }

        // --- Phase B: Node #8 joins the saturated 7-node room -> smooth make-before-break ---
        await createAndStartNode(7, maxLinks: 3);
        final allEight = [...initialAlive, 7];
        await pumpScans(allEight, rounds: 6);

        final aliveKeysB = [for (final i in allEight) nodeKeys[i]];
        final activeB = bus.activeEdgeSet(aliveKeysB);
        expect(_isGraphConnected(aliveKeysB.toSet(), activeB), isTrue);

        // Verify all 8 nodes agree on canonical targetEdges and bounded degree!
        final target0B = engines[0].currentTopologyPlan!.targetEdges;
        for (final i in allEight) {
          expect(engines[i].currentTopologyPlan!.targetEdges, equals(target0B));
          expect(engines[i].activeLinkCount, greaterThanOrEqualTo(2));
          expect(
            engines[i].activeLinkCount,
            lessThanOrEqualTo(transports[i].maxLinks),
            reason: 'Node $i converged back to <= maxLinks after join',
          );
        }

        // Verify Node 0's live 3-category map reports connected, connectable, AND indirect peers!
        final snap0 = engines[0].getTopologySnapshot();
        expect(snap0['connectedCount'] as int, inInclusiveRange(2, 3));
        expect(snap0['connectableCount'] as int, equals(7));
        expect(snap0['indirectCount'] as int, greaterThan(0));

        // Message from newcomer Node 8 propagates across the reconfigured overlay to all 8 nodes!
        final msg2 = TextMessage()
          ..msgId = '22222222-2222-4000-8000-000000000002'
          ..originNodeId = nodeIds[7]
          ..textContent = 'hello-from-newcomer-8'
          ..timestamp = Int64(1700000002000);
        final row2 = await dbs[7].upsertTextMessageWithRow(msg2);
        engines[7].onLocalRowWritten('messages', row2);
        await Future<void>.delayed(const Duration(milliseconds: 250));

        for (final i in allEight) {
          final msgs = await dbs[i].fetchTextMessages();
          expect(
            msgs.any((m) => m.msgId == msg2.msgId),
            isTrue,
            reason: 'Node $i received msg2 from newcomer Node 8',
          );
        }

        // --- Phase C: Abruptly kill Node 1 (hub leaves!) -> smooth self-healing ---
        bus.unregister(nodeKeys[1]);
        await engines[1].stop();
        final survivors = [0, 2, 3, 4, 5, 6, 7];

        // Clear dead peer from remaining nodes' local scan cache to simulate walking out of range.
        await Future<void>.delayed(const Duration(milliseconds: 120));
        await pumpScans(survivors, rounds: 5);

        final aliveKeysC = [for (final i in survivors) nodeKeys[i]];
        final activeC = bus.activeEdgeSet(aliveKeysC);
        expect(
          _isGraphConnected(aliveKeysC.toSet(), activeC),
          isTrue,
          reason: 'Surviving 7 nodes healed after hub Node 1 departed',
        );

        final msg3 = TextMessage()
          ..msgId = '33333333-3333-4000-8000-000000000003'
          ..originNodeId = nodeIds[2]
          ..textContent = 'after-node-1-left'
          ..timestamp = Int64(1700000003000);
        final row3 = await dbs[2].upsertTextMessageWithRow(msg3);
        engines[2].onLocalRowWritten('messages', row3);
        await Future<void>.delayed(const Duration(milliseconds: 250));

        for (final i in survivors) {
          final msgs = await dbs[i].fetchTextMessages();
          expect(
            msgs.any((m) => m.msgId == msg3.msgId),
            isTrue,
            reason: 'Survivor Node $i received msg3 after Node 1 left',
          );
        }
      } finally {
        for (var i = 0; i < engines.length; i++) {
          if (i != 1) await engines[i].stop();
          transports[i].dispose();
          await dbs[i].dispose();
        }
      }
    },
  );
}
