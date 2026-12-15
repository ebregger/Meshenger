import 'dart:async';
import 'dart:convert';
import 'dart:io' show zlib;
import 'dart:typed_data';

import 'package:bluetooth_app/services/ble_discovery_service.dart';
import 'package:bluetooth_app/services/mesh_payload_limits.dart';
import 'package:bluetooth_app/services/native_mesh_service.dart';

import 'fake_ble_peer.dart';

/// In-memory, chunked transport using the production native-event boundary.
class FakeMeshBluetooth {
  int connectionCount = 0;
  int interruptedTransfers = 0;
  int chunkCount = 0;
  int bytesTransferred = 0;

  FakeMeshConnection connect(FakeBlePeer peer) {
    if (!BleDiscoveryService.advertisesMeshService(peer.advertisement)) {
      throw StateError('Fake peer did not advertise the Meshenger service');
    }
    final connection = FakeMeshConnection._(this, peer);
    connectionCount++;
    return connection;
  }

  Future<Map<String, dynamic>> transferFrame({
    required String senderNodeId,
    required String senderMac,
    required int senderDatabaseHash,
    required Map<String, dynamic> frame,
  }) async {
    final peer = FakeBlePeer(
      nodeId: senderNodeId,
      macAddress: senderMac,
      databaseHash: senderDatabaseHash,
    );
    final connection = connect(peer);
    try {
      return connection.transfer(zlib.encode(utf8.encode(jsonEncode(frame))));
    } finally {
      await connection.disconnect();
    }
  }
}

/// One reusable link. Both directions share the same connection and transport
/// budget in round-based simulations.
class FakeMeshConnection {
  FakeMeshConnection._(this._radio, this._peer) {
    _subscription = NativeMeshService(
      incomingEvents: _peer.events,
    ).incomingPayloads.listen(_events.add);
    _peer.connect();
    _peer.markReady();
    if (_events.length != 2 ||
        !_events.first.isServerConnect ||
        !_events.last.isServerReady) {
      throw StateError('Fake BLE connection did not become ready');
    }
    _events.clear();
  }

  final FakeMeshBluetooth _radio;
  final FakeBlePeer _peer;
  final _events = <IncomingBleChunk>[];
  late final StreamSubscription<IncomingBleChunk> _subscription;
  bool _connected = true;

  Map<String, dynamic> transfer(List<int> compressed) {
    _send(compressed);
    _peer.endTransfer();
    final chunks = _events.map((event) => event.bytes);
    final bytes = Uint8List.fromList(chunks.expand((chunk) => chunk).toList());
    final end = bytes.length - 7;
    if (end < 0 || ascii.decode(bytes.sublist(end)) != '||EOF||') {
      throw StateError('Fake BLE transfer did not end with the EOF marker');
    }
    _radio.chunkCount += _events.length;
    _radio.bytesTransferred += end;
    _events.clear();
    return MeshPayloadLimits.decodeEnvelope(bytes.sublist(0, end));
  }

  Future<void> interrupt(List<int> compressed) async {
    _send(compressed.take(compressed.length ~/ 2).toList());
    if (_events.isEmpty) throw StateError('No partial frame to interrupt');
    _radio.interruptedTransfers++;
    await disconnect();
  }

  void _send(List<int> compressed) {
    if (!_connected) throw StateError('Fake BLE link is disconnected');
    _peer.sendBytes(Uint8List.fromList(compressed), chunkSize: 20);
  }

  Future<void> disconnect() async {
    if (!_connected) return;
    _peer.disconnect();
    if (!_events.last.isServerDisconnect) {
      throw StateError('Fake BLE disconnect was not delivered');
    }
    _connected = false;
    _events.clear();
    await _peer.close();
    await _subscription.cancel();
  }
}
