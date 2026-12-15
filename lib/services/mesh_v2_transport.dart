import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../constants/ble_constants.dart';
import 'mesh_topology_solver.dart';
import 'native_ble_radio.dart';

/// Parsed v2 advertisement (`MSH2` scan response + optional `0xFFE1` primary tag).
class MeshV2Advert {
  const MeshV2Advert({
    required this.macAddress,
    required this.rssi,
    required this.seenAt,
    required this.advertisesService,
    required this.primaryTagHex,
    required this.nodeKeyHex,
    required this.dbHash64,
    required this.l2capPsm,
    required this.caps,
  });

  static const int cap2mPhy = 1 << 0;
  static const int capL2capCoc = 1 << 1;
  static const int capConstrained = 1 << 2;
  static const int capSlotsFull = 1 << 3;

  static const int bearerL2cap = 1;
  static const int bearerGatt = 2;

  final String macAddress;
  final int rssi;
  final DateTime seenAt;
  final bool advertisesService;
  final String? primaryTagHex;
  final String? nodeKeyHex;
  final int? dbHash64;
  final int l2capPsm;
  final int caps;

  bool get hasV2Payload => nodeKeyHex != null && dbHash64 != null;
  bool get supportsL2cap =>
      (caps & capL2capCoc) != 0 && l2capPsm >= 0x0080 && l2capPsm <= 0x00FF;
  bool get supports2mPhy => (caps & cap2mPhy) != 0;
  bool get isConstrainedHardware => (caps & capConstrained) != 0;
  bool get slotsFull => (caps & capSlotsFull) != 0;
  int get inferredMaxLinks => isConstrainedHardware || !supports2mPhy
      ? 2
      : (supportsL2cap ? 4 : 3);

  static MeshV2Advert? parse(MeshScanResult r) {
    final advertisesService = r.serviceUuids.any(
      (u) => u.toLowerCase() == meshServiceUuid,
    );
    final tagBytes = r.manufacturerData[0xFFE1];
    String? primaryTagHex;
    if (tagBytes != null && tagBytes.length >= 4) {
      primaryTagHex = _toHex(tagBytes, 0, 4);
    }

    final raw = r.manufacturerData[meshManufacturerId];
    if (raw != null &&
        raw.length >= 23 &&
        raw[0] == 0x4D && // M
        raw[1] == 0x53 && // S
        raw[2] == 0x48 && // H
        raw[3] == 0x32) {
      // 2
      final keyHex = _toHex(raw, 4, 8);
      final bd = ByteData.sublistView(Uint8List.fromList(raw));
      final hi = bd.getUint32(12, Endian.big);
      final lo = bd.getUint32(16, Endian.big);
      final dbHash64 = (hi << 32) | lo;
      final psm = bd.getUint16(20, Endian.big);
      final caps = raw[22] & 0xFF;
      return MeshV2Advert(
        macAddress: r.macAddress,
        rssi: r.rssi,
        seenAt: r.seenAt,
        advertisesService: advertisesService,
        primaryTagHex: primaryTagHex ?? keyHex.substring(0, 8),
        nodeKeyHex: keyHex,
        dbHash64: dbHash64,
        l2capPsm: psm,
        caps: caps,
      );
    }

    if (!advertisesService) return null;
    return MeshV2Advert(
      macAddress: r.macAddress,
      rssi: r.rssi,
      seenAt: r.seenAt,
      advertisesService: true,
      primaryTagHex: primaryTagHex,
      nodeKeyHex: null,
      dbHash64: null,
      l2capPsm: 0,
      caps: 0,
    );
  }

  static bool shouldInitiate({
    required String localNodeKeyHex,
    required String remoteNodeKeyHex,
    required bool localSupportsL2cap,
    required bool remoteSupportsL2cap,
  }) {
    if (localNodeKeyHex == remoteNodeKeyHex) return false;
    if (localSupportsL2cap != remoteSupportsL2cap) {
      return localSupportsL2cap;
    }
    final parity =
        MeshTopologySolver.pairHash32(localNodeKeyHex, remoteNodeKeyHex) & 1;
    return parity == 0
        ? localNodeKeyHex.compareTo(remoteNodeKeyHex) < 0
        : localNodeKeyHex.compareTo(remoteNodeKeyHex) > 0;
  }

  static String _toHex(List<int> bytes, int start, int length) {
    final sb = StringBuffer();
    for (var i = 0; i < length; i++) {
      sb.write((bytes[start + i] & 0xFF).toRadixString(16).padLeft(2, '0'));
    }
    return sb.toString();
  }
}

sealed class V2TransportEvent {
  const V2TransportEvent();
}

final class V2LinkUpEvent extends V2TransportEvent {
  const V2LinkUpEvent({
    required this.linkId,
    required this.macAddress,
    required this.bearer,
    required this.bearerRank,
    required this.isOutbound,
    required this.mtu,
    required this.txPhy,
    required this.rxPhy,
  });

  final String linkId;
  final String macAddress;
  final String bearer;
  final int bearerRank;
  final bool isOutbound;
  final int mtu;
  final int txPhy;
  final int rxPhy;
}

final class V2LinkDownEvent extends V2TransportEvent {
  const V2LinkDownEvent({
    required this.linkId,
    required this.peerNodeId,
    required this.macAddress,
    required this.bearer,
    required this.reason,
  });

  final String linkId;
  final String peerNodeId;
  final String macAddress;
  final String bearer;
  final String reason;
}

final class V2FrameEvent extends V2TransportEvent {
  const V2FrameEvent({
    required this.linkId,
    required this.peerNodeId,
    required this.macAddress,
    required this.bearer,
    required this.payload,
  });

  final String linkId;
  final String peerNodeId;
  final String macAddress;
  final String bearer;
  final Uint8List payload;
}

final class V2ConnectFailedEvent extends V2TransportEvent {
  const V2ConnectFailedEvent({
    required this.macAddress,
    required this.peerNodeKeyHex,
    required this.bearer,
    required this.error,
  });

  final String macAddress;
  final String peerNodeKeyHex;
  final String bearer;
  final String error;
}

final class V2TransportResetEvent extends V2TransportEvent {
  const V2TransportResetEvent();
}

final class V2MeshStopRequestedEvent extends V2TransportEvent {
  const V2MeshStopRequestedEvent();
}

class V2TransportCapabilities {
  const V2TransportCapabilities({
    required this.ownAddress,
    required this.nodeKeyHex,
    required this.l2capPsm,
    required this.supports2mPhy,
    required this.supportsL2capCoc,
    this.recommendedMaxLinks = 4,
    required this.sdkInt,
  });

  final String ownAddress;
  final String nodeKeyHex;
  final int l2capPsm;
  final bool supports2mPhy;
  final bool supportsL2capCoc;
  final int recommendedMaxLinks;
  final int sdkInt;
}

/// Abstract v2 transport interface so [MeshV2SyncEngine] can run over either
/// native Android Bluetooth or an in-memory multi-node simulator in unit tests.
abstract class MeshV2TransportClient {
  Stream<V2TransportEvent> get events;

  Future<V2TransportCapabilities> startTransport({
    required String nodeId,
    required Uint8List dbHashBytes,
  });

  Future<void> resetTransport();

  Future<void> updateAdvertiserHash(Uint8List dbHashBytes);

  Future<bool> connectPeer({
    required String macAddress,
    required String peerNodeKeyHex,
    required int l2capPsm,
    required int bearerRank,
  });

  Future<bool> bindLinkPeer({
    required String linkId,
    required String peerNodeId,
  });

  Future<bool> disconnectPeer({
    String? linkId,
    String? peerNodeId,
    String reason = 'topology_reconfig',
  });

  Future<bool> sendFrame({
    String? linkId,
    String? peerNodeId,
    required Uint8List payload,
    bool highPriority = false,
  });

  Future<List<String>> broadcastFrame({
    required Uint8List payload,
    Set<String> excludePeerIds = const <String>{},
    bool highPriority = true,
  });

  Future<Map<String, dynamic>> getTransportStats();

  Future<Map<String, dynamic>> runLinkBenchmark({
    required String peerNodeId,
    int pingCount = 20,
    int bulkBytes = 128 * 1024,
  });

  Future<void> startForegroundService();
  Future<void> stopForegroundService();
  Future<void> setForegroundServiceActive(bool active);
  Future<bool> forceToggleBluetooth();
}

/// Production Android MethodChannel / EventChannel bridge to [MeshTransportManager].
class NativeMeshV2Transport implements MeshV2TransportClient {
  NativeMeshV2Transport({Stream<Object?>? rawEvents})
    : _events = (rawEvents ?? _eventsChannel.receiveBroadcastStream())
          .map(_parseEvent)
          .where((e) => e != null)
          .cast<V2TransportEvent>()
          .asBroadcastStream();

  static const MethodChannel _methodChannel = MethodChannel(
    'com.featherfawks.mesh/ble',
  );
  static const EventChannel _eventsChannel = EventChannel(
    'com.featherfawks.mesh/ble_events',
  );

  final Stream<V2TransportEvent> _events;

  @override
  Stream<V2TransportEvent> get events => _events;

  @override
  Future<V2TransportCapabilities> startTransport({
    required String nodeId,
    required Uint8List dbHashBytes,
  }) async {
    final raw = await _methodChannel.invokeMapMethod<Object?, Object?>(
      'v2_start_transport',
      <String, Object?>{'nodeId': nodeId, 'hash': dbHashBytes},
    );
    final map = raw ?? const <Object?, Object?>{};
    return V2TransportCapabilities(
      ownAddress: map['ownAddress']?.toString() ?? '',
      nodeKeyHex: map['nodeKeyHex']?.toString() ?? '',
      l2capPsm: (map['l2capPsm'] as num?)?.toInt() ?? 0,
      supports2mPhy: map['supports2mPhy'] == true,
      supportsL2capCoc: map['supportsL2capCoc'] == true,
      recommendedMaxLinks:
          (map['recommendedMaxLinks'] as num?)?.toInt() ?? 4,
      sdkInt: (map['sdkInt'] as num?)?.toInt() ?? 28,
    );
  }

  @override
  Future<void> resetTransport() async {
    try {
      await _methodChannel.invokeMethod<void>('v2_reset_transport');
    } on PlatformException catch (e) {
      debugPrint('🔥 v2_reset_transport failed: ${e.message}');
    }
  }

  @override
  Future<void> updateAdvertiserHash(Uint8List dbHashBytes) async {
    try {
      await _methodChannel.invokeMethod<void>(
        'v2_update_hash',
        <String, Object?>{'hash': dbHashBytes},
      );
    } on PlatformException catch (e) {
      debugPrint('🔥 v2_update_hash failed: ${e.message}');
    }
  }

  @override
  Future<bool> connectPeer({
    required String macAddress,
    required String peerNodeKeyHex,
    required int l2capPsm,
    required int bearerRank,
  }) async {
    try {
      return await _methodChannel.invokeMethod<bool>(
            'v2_connect_peer',
            <String, Object?>{
              'macAddress': macAddress,
              'peerNodeKeyHex': peerNodeKeyHex,
              'l2capPsm': l2capPsm,
              'bearerRank': bearerRank,
            },
          ) ??
          false;
    } on PlatformException catch (e) {
      debugPrint('🔥 v2_connect_peer failed: ${e.message}');
      return false;
    }
  }

  @override
  Future<bool> bindLinkPeer({
    required String linkId,
    required String peerNodeId,
  }) async {
    try {
      return await _methodChannel.invokeMethod<bool>(
            'v2_bind_peer',
            <String, Object?>{'linkId': linkId, 'peerNodeId': peerNodeId},
          ) ??
          false;
    } on PlatformException {
      return false;
    }
  }

  @override
  Future<bool> disconnectPeer({
    String? linkId,
    String? peerNodeId,
    String reason = 'topology_reconfig',
  }) async {
    try {
      return await _methodChannel.invokeMethod<bool>(
            'v2_disconnect_peer',
            <String, Object?>{
              'linkId': linkId,
              'peerNodeId': peerNodeId,
              'reason': reason,
            },
          ) ??
          false;
    } on PlatformException {
      return false;
    }
  }

  @override
  Future<bool> sendFrame({
    String? linkId,
    String? peerNodeId,
    required Uint8List payload,
    bool highPriority = false,
  }) async {
    try {
      return await _methodChannel.invokeMethod<bool>(
            'v2_send_frame',
            <String, Object?>{
              'linkId': linkId,
              'peerNodeId': peerNodeId,
              'payload': payload,
              'highPriority': highPriority,
            },
          ) ??
          false;
    } on PlatformException catch (e) {
      debugPrint('🔥 v2_send_frame failed: ${e.message}');
      return false;
    }
  }

  @override
  Future<List<String>> broadcastFrame({
    required Uint8List payload,
    Set<String> excludePeerIds = const <String>{},
    bool highPriority = true,
  }) async {
    try {
      final raw = await _methodChannel.invokeMethod<List<Object?>>(
        'v2_broadcast_frame',
        <String, Object?>{
          'payload': payload,
          'excludePeerIds': excludePeerIds.toList(growable: false),
          'highPriority': highPriority,
        },
      );
      if (raw == null) return const [];
      return [
        for (final item in raw)
          if (item != null) item.toString(),
      ];
    } on PlatformException catch (e) {
      debugPrint('🔥 v2_broadcast_frame failed: ${e.message}');
      return const [];
    }
  }

  @override
  Future<Map<String, dynamic>> getTransportStats() async {
    try {
      final raw = await _methodChannel.invokeMapMethod<Object?, Object?>(
        'v2_transport_stats',
      );
      return _deepStringMap(raw ?? const <Object?, Object?>{});
    } on PlatformException catch (e) {
      return <String, dynamic>{'error': e.message ?? 'stats_failed'};
    }
  }

  @override
  Future<Map<String, dynamic>> runLinkBenchmark({
    required String peerNodeId,
    int pingCount = 20,
    int bulkBytes = 128 * 1024,
  }) async {
    try {
      final raw = await _methodChannel.invokeMapMethod<Object?, Object?>(
        'v2_bench_link',
        <String, Object?>{
          'peerNodeId': peerNodeId,
          'pingCount': pingCount,
          'bulkBytes': bulkBytes,
        },
      );
      return _deepStringMap(raw ?? const <Object?, Object?>{});
    } on PlatformException catch (e) {
      return <String, dynamic>{'ok': false, 'error': e.message ?? 'bench_failed'};
    }
  }

  @override
  Future<void> startForegroundService() async {
    await _methodChannel.invokeMethod<bool>('start_mesh_foreground_service');
  }

  @override
  Future<void> stopForegroundService() async {
    try {
      await _methodChannel.invokeMethod<void>('stop_mesh_foreground_service');
    } on PlatformException catch (e) {
      debugPrint('🔥 stop_mesh_foreground_service failed: ${e.message}');
    }
  }

  @override
  Future<void> setForegroundServiceActive(bool active) async {
    try {
      await _methodChannel.invokeMethod<bool>(
        'set_mesh_foreground_service_active',
        <String, Object?>{'active': active},
      );
    } on PlatformException catch (e) {
      debugPrint('🔥 set_mesh_foreground_service_active failed: ${e.message}');
    }
  }

  @override
  Future<bool> forceToggleBluetooth() async {
    return await _methodChannel.invokeMethod<bool>('force_toggle_bluetooth') ??
        false;
  }

  static V2TransportEvent? _parseEvent(Object? raw) {
    if (raw is! Map) return null;
    final map = Map<Object?, Object?>.from(raw);
    final event = map['event']?.toString();
    switch (event) {
      case 'v2_link_up':
        return V2LinkUpEvent(
          linkId: map['linkId']?.toString() ?? '',
          macAddress: map['mac']?.toString() ?? '',
          bearer: map['bearer']?.toString() ?? 'unknown',
          bearerRank: (map['bearerRank'] as num?)?.toInt() ?? 0,
          isOutbound: map['isOutbound'] == true,
          mtu: (map['mtu'] as num?)?.toInt() ?? 23,
          txPhy: (map['txPhy'] as num?)?.toInt() ?? 1,
          rxPhy: (map['rxPhy'] as num?)?.toInt() ?? 1,
        );
      case 'v2_link_down':
        return V2LinkDownEvent(
          linkId: map['linkId']?.toString() ?? '',
          peerNodeId: map['peerNodeId']?.toString() ?? '',
          macAddress: map['mac']?.toString() ?? '',
          bearer: map['bearer']?.toString() ?? 'unknown',
          reason: map['reason']?.toString() ?? '',
        );
      case 'v2_frame':
        final rawPayload = map['payload'];
        final bytes = rawPayload is Uint8List
            ? rawPayload
            : rawPayload is List
            ? Uint8List.fromList(rawPayload.cast<int>())
            : Uint8List(0);
        return V2FrameEvent(
          linkId: map['linkId']?.toString() ?? '',
          peerNodeId: map['peerNodeId']?.toString() ?? '',
          macAddress: map['mac']?.toString() ?? '',
          bearer: map['bearer']?.toString() ?? 'unknown',
          payload: bytes,
        );
      case 'v2_connect_failed':
        return V2ConnectFailedEvent(
          macAddress: map['mac']?.toString() ?? '',
          peerNodeKeyHex: map['peerNodeKeyHex']?.toString() ?? '',
          bearer: map['bearer']?.toString() ?? 'unknown',
          error: map['error']?.toString() ?? '',
        );
      case 'v2_transport_reset':
        return const V2TransportResetEvent();
      case 'mesh_service_stop_requested':
        return const V2MeshStopRequestedEvent();
      default:
        return null;
    }
  }

  static Map<String, dynamic> _deepStringMap(Map<Object?, Object?> input) {
    final out = <String, dynamic>{};
    for (final entry in input.entries) {
      final k = entry.key?.toString();
      if (k == null) continue;
      out[k] = _normalizeValue(entry.value);
    }
    return out;
  }

  static Object? _normalizeValue(Object? v) {
    if (v is Map) return _deepStringMap(Map<Object?, Object?>.from(v));
    if (v is List) return [for (final item in v) _normalizeValue(item)];
    return v;
  }
}
