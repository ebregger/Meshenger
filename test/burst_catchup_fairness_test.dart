import 'dart:convert';
import 'dart:io' show zlib;
import 'dart:math';

import 'package:bluetooth_app/services/ble_discovery_service.dart';
import 'package:bluetooth_app/services/database_service.dart';
import 'package:bluetooth_app/services/mesh_payload_limits.dart';
import 'package:bluetooth_app/services/offer_reply_planner.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite_crdt/sqlite_crdt.dart';

import 'fakes/fake_ble_peer.dart';
import 'fakes/fake_mesh_bluetooth.dart';

const _burstRounds = 45;

void main() {
  test(
    'bidirectional urgent traffic repairs early gaps across a link failure',
    () async {
      final a = await _database('A');
      final b = await _database('B');
      final radio = FakeMeshBluetooth();
      FakeMeshConnection connect(int round) => radio.connect(
        FakeBlePeer(
          nodeId: 'fixture-peer',
          macAddress: '02:00:00:00:00:01',
          connectionId: 'fixture-link-$round',
        ),
      );
      var link = connect(1);
      addTearDown(() => link.disconnect());
      final transcript = <Map<String, dynamic>>[];
      final pending = <String>{};
      final seenByA = <String>{};
      final seenByB = <String>{};

      await _write(a, [for (var i = 0; i < 160; i++) 'seed-$i'], 0, 0);
      await b.mergeSyncChangeset(await a.getDeltaChangeset({}));
      for (final (actor, db) in [('A', a), ('B', b)]) {
        final ids = [
          for (var i = 0; i < 24; i++)
            'early-$actor-${i.toString().padLeft(2, '0')}',
        ];
        await _write(db, ids, 0, 400);
        pending.addAll(ids);
        // Publish newer clocks past the holes so a version vector hides them.
        await _write(
          db,
          [for (var i = 0; i < 8; i++) 'anchor-$actor-$i'],
          0,
          500,
        );
      }
      final anchorA = await a.getNewestRowsChangeset(maxRows: 8);
      final anchorB = await b.getNewestRowsChangeset(maxRows: 8);
      await a.mergeSyncChangeset(anchorB);
      await b.mergeSyncChangeset(anchorA);
      expect(await a.getDeltaChangeset(await b.getVersionVector()), isEmpty);
      expect(await b.getDeltaChangeset(await a.getVersionVector()), isEmpty);

      final exchange = _Exchange(a, b, await _buckets(b));
      final delayedWhileConnected = <String>[];
      var earlyAtBurstEnd = 0;
      var liveAtBurstEnd = 0;
      for (var round = 1; round <= _burstRounds + 20; round++) {
        final urgent = round <= _burstRounds;
        final sent = <String>[];
        if (urgent) {
          for (final (actor, db, offset) in [('A', a, 0), ('B', b, 1)]) {
            final ids = [
              for (var i = 0; i < 6; i++)
                'live-$actor-${round.toString().padLeft(2, '0')}-$i',
            ];
            await _write(db, ids, round, offset);
            sent.addAll(ids);
            pending.addAll(ids);
          }
        }
        if (round == 15) link = connect(round);
        if (round <= 11 || round >= 15) {
          await exchange.run(link, urgent: urgent, disconnect: round == 11);
        }
        Future<List<String>> newReceipts(
          DatabaseService db,
          Set<String> seen,
          String sender,
        ) async {
          final ids =
              (await db.fetchTextMessages())
                  .map((message) => message.msgId)
                  .where(
                    (id) =>
                        (id.startsWith('early-$sender-') ||
                            id.startsWith('live-$sender-')) &&
                        seen.add(id),
                  )
                  .toList()
                ..sort();
          for (final id in ids) {
            expect(pending.remove(id), isTrue);
          }
          return ids;
        }

        final receivedByA = await newReceipts(a, seenByA, 'B');
        final receivedByB = await newReceipts(b, seenByB, 'A');
        transcript.add({
          'round': round,
          'sent': sent,
          'received_a': receivedByA,
          'received_b': receivedByB,
        });
        if (round < 11 || round >= 15) {
          delayedWhileConnected.addAll(sent.where(pending.contains));
        }
        final receipts = [...seenByA, ...seenByB];
        if (round == _burstRounds) {
          earlyAtBurstEnd = receipts
              .where((id) => id.startsWith('early-'))
              .length;
          liveAtBurstEnd = receipts.length - earlyAtBurstEnd;
        }
        if (round >= _burstRounds && pending.isEmpty) break;
      }

      // The receipt tool consumes this transcript with the same /messages
      // accounting used on phones. The timestamps are simulated round times.
      if (const bool.fromEnvironment('CATCHUP_TRANSCRIPT')) {
        final result = {
          'connections': radio.connectionCount,
          'interrupted_transfers': radio.interruptedTransfers,
          'reconnect_round': 15,
          'burst_rounds': _burstRounds,
          'rounds': transcript,
        };
        // ignore: avoid_print
        print('CATCHUP_TRANSCRIPT ${jsonEncode(result)}');
      }
      expect(pending, isEmpty, reason: 'every exact opposite-peer ID arrived');
      expect(radio.connectionCount, 2);
      expect(radio.interruptedTransfers, 1);
      expect(await a.getDatabaseHash(), await b.getDatabaseHash());
      expect(earlyAtBurstEnd, 48, reason: 'repair must progress during writes');
      expect(
        delayedWhileConnected,
        isEmpty,
        reason: 'live writes keep their turn',
      );
      expect(liveAtBurstEnd, greaterThanOrEqualTo(500));
      expect(transcript.last['round'], lessThanOrEqualTo(47));
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );
  test(
    'mixed frames preserve live rows and suppress repair-only relay',
    () async {
      final sender = await _database('sender');
      final receiver = await _database('receiver');
      await _write(sender, ['gap'], 1, 0);
      await _write(sender, ['live'], 2, 0);
      final newest = await sender.getNewestRowsChangeset(maxRows: 1);
      final envelope = <String, dynamic>{'type': 'delta', 'data': newest};

      final bytes = await BleDiscoveryService.encodeUrgentWindowFrame(
        sender,
        envelope,
        dataKey: 'data',
        peerId: receiver.localNodeId,
        remoteBuckets: await _buckets(receiver),
      );
      final decoded = MeshPayloadLimits.decodeEnvelope(bytes);
      final data = Map<String, dynamic>.from(decoded['data'] as Map);
      expect((data['messages'] as List).map((row) => row['msg_id']), [
        'live',
        'gap',
      ]);
      final live = OfferReplyPlanner.liveChangeset(decoded, data);
      expect(await receiver.hasNewerIncomingMessages(live), isTrue);
      await receiver.mergeSyncChangeset(live);
      expect(await receiver.hasNewerIncomingMessages(data), isTrue);
      expect(await receiver.hasNewerIncomingMessages(live), isFalse);
      await receiver.mergeSyncChangeset(data);
      expect(
        (await receiver.fetchTextMessages()).map((row) => row.msgId).toSet(),
        {'gap', 'live'},
      );
    },
  );

  test(
    'an oversized repair slice leaves the original urgent frame intact',
    () async {
      final sender = await _database('sender');
      final receiver = await _database('receiver');
      final random = Random(712);
      String text(int length) =>
          base64Encode(List.generate(length, (_) => random.nextInt(256)));

      await _write(sender, ['gap'], 1, 0, text: text(10 * 1024));
      await _write(sender, ['live'], 2, 0, text: text(43 * 1024));
      final newest = await sender.getNewestRowsChangeset(maxRows: 1);
      final envelope = <String, dynamic>{
        'type': 'offer',
        'initiator_data': newest,
      };
      final expected = _encode(envelope);
      expect(expected.length, lessThan(BleDiscoveryService.maxOfferPushBytes));
      final bytes = await BleDiscoveryService.encodeUrgentWindowFrame(
        sender,
        envelope,
        dataKey: 'initiator_data',
        peerId: receiver.localNodeId,
        remoteBuckets: await _buckets(receiver),
      );
      expect(bytes, expected);
      expect(envelope['initiator_data'], newest);
      expect(
        envelope.containsKey(BleDiscoveryService.piggybackRepairIdsKey),
        isFalse,
      );

      final legacy = await BleDiscoveryService.encodeUrgentWindowFrame(
        sender,
        envelope,
        dataKey: 'initiator_data',
        peerId: receiver.localNodeId,
        remoteBuckets: null,
      );
      expect(legacy, expected);
    },
  );
}

Future<DatabaseService> _database(String actor) async {
  final crdt = await SqliteCrdt.openInMemory();
  await crdt.resetNodeId('fixture-$actor');
  final db = DatabaseService.forTesting(crdt);
  addTearDown(db.dispose);
  await db.init();
  return db;
}

Future<void> _write(
  DatabaseService db,
  List<String> ids,
  int round,
  int offset, {
  String text = 'identical text',
}) {
  final epoch = DateTime.utc(2020).add(Duration(seconds: round));
  return db.mergeSyncChangeset({
    'messages': [
      for (final (index, id) in ids.indexed)
        {
          'msg_id': id,
          'origin_node_id': db.localNodeId,
          'text_content': text,
          'timestamp': epoch.millisecondsSinceEpoch,
          'conversation_id': 'public',
          'is_deleted': 0,
          'node_id': db.localNodeId,
          'hlc': Hlc(epoch, offset + 2 * index, db.localNodeId).toString(),
        },
    ],
  });
}

Future<List<int>> _buckets(DatabaseService db) async =>
    DatabaseService.decodeBucketFingerprints(
      await db.getBucketFingerprintBlob(),
    );

List<int> _encode(Map<String, dynamic> envelope) =>
    zlib.encode(utf8.encode(jsonEncode(envelope)));

/// Runs the offer and reply payload decisions at fixed intervals. Android
/// controls the intervals and link lease on hardware.
class _Exchange {
  _Exchange(this.a, this.b, this.bBuckets);

  final DatabaseService a;
  final DatabaseService b;
  List<int> bBuckets;

  Future<void> run(
    FakeMeshConnection link, {
    required bool urgent,
    required bool disconnect,
  }) async {
    final offer = <String, dynamic>{
      'type': 'offer',
      'sender_id': a.localNodeId,
      'sender_hash': await a.getDatabaseHash(),
      'vector': await a.getVersionVector(),
      'fps_b': base64Encode(await a.getBucketFingerprintBlob()),
      'initiator_data': urgent
          ? await BleDiscoveryService.urgentHandshakeNewest(a, b.localNodeId)
          : await a.getRowsForMismatchedBuckets(
              bBuckets,
              maxRows: BleDiscoveryService.repairPageRows,
              peerKey: b.localNodeId,
            ),
    };
    final offerBytes = urgent
        ? await BleDiscoveryService.encodeUrgentWindowFrame(
            a,
            offer,
            dataKey: 'initiator_data',
            peerId: b.localNodeId,
            remoteBuckets: bBuckets,
          )
        : _encode(offer);
    if (disconnect) {
      await link.interrupt(offerBytes);
      return;
    }
    final receivedOffer = link.transfer(offerBytes);
    await b.mergeSyncChangeset(
      Map<String, dynamic>.from(receivedOffer['initiator_data'] as Map),
    );
    final aBuckets = DatabaseService.decodeBucketFingerprints(
      base64Decode(receivedOffer['fps_b'] as String),
    );
    Future<Map<String, dynamic>> newest() => urgent
        ? BleDiscoveryService.urgentHandshakeNewest(b, a.localNodeId)
        : b.getNewestRowsChangeset(maxRows: 8);
    final bHash = await b.getDatabaseHash();
    final replyPlan = await OfferReplyPlanner.plan(
      delta: urgent
          ? await newest()
          : await b.getDeltaChangeset(
              Map<String, dynamic>.from(receivedOffer['vector'] as Map),
              maxRows: 25,
            ),
      deepBucketsMismatch: false,
      fingerprints: PeerFingerprints.usable,
      windowHashesDiffer: receivedOffer['sender_hash'] != bHash,
      deepRows: () async => {},
      windowRows: () => b.getRowsForMismatchedBuckets(
        aBuckets,
        maxRows: BleDiscoveryService.repairPageRows,
        peerKey: a.localNodeId,
      ),
      hashRepairRows: () async => {},
      newestRows: newest,
    );
    final reply = <String, dynamic>{
      'type': 'delta',
      'sender_id': b.localNodeId,
      'sender_hash': bHash,
      'fps_b': base64Encode(await b.getBucketFingerprintBlob()),
      if (replyPlan.isRepair) BleDiscoveryService.repairFlagKey: true,
      'data': replyPlan.delta,
    };
    final replyBytes = urgent && !replyPlan.isRepair
        ? await BleDiscoveryService.encodeUrgentWindowFrame(
            b,
            reply,
            dataKey: 'data',
            peerId: a.localNodeId,
            remoteBuckets: aBuckets,
          )
        : _encode(reply);
    final receivedReply = link.transfer(replyBytes);
    await a.mergeSyncChangeset(
      Map<String, dynamic>.from(receivedReply['data'] as Map),
    );
    bBuckets = DatabaseService.decodeBucketFingerprints(
      base64Decode(receivedReply['fps_b'] as String),
    );
  }
}
