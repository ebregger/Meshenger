import 'dart:async';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/legacy.dart';

import '../models/generated/mesh_data.pb.dart';
import '../services/ble_discovery_service.dart';
import '../services/local_write_hook.dart';
import '../services/mesh_v2_sync_engine.dart';
import '../services/mesh_v2_transport.dart';
import '../services/native_ble_radio.dart';
import '../utils/ble_permission_result.dart';
import '../utils/permissions_helper.dart';
import 'ble_network_state.dart';
import 'database_provider.dart';
import 'identity_provider.dart';

/// Bluetooth adapter, permissions, and Meshenger v2 pure-Bluetooth mesh session.
class BleNetworkNotifier extends StateNotifier<BleNetworkState> {
  BleNetworkNotifier(this._ref) : super(BleNetworkState.initial) {
    _transport = NativeMeshV2Transport();
    _engine = MeshV2SyncEngine(
      transport: _transport,
      getDatabase: () => _ref.read(databaseProvider.future),
      onPresenceChanged: _handlePresenceChanged,
      onMessagesRelayed: BleDiscoveryService.markMessagesRelayed,
      onPeerDiscovered: _onPeerDiscovered,
      onMeshStopRequested: () => unawaited(_stopMeshSession()),
      onScannerError: _handleScannerError,
      onScannerStalled: _handleScannerStalled,
    );

    _localWriteHook = (messageId) =>
        onLocalDatabaseWrite(messageId: messageId, source: 'chat_hook');
    _localRowHook = (table, row) => onLocalRowWritten(table, row);
    onLocalCrdtWrite = _localWriteHook;
    onLocalCrdtRowWritten = _localRowHook;

    Future<void>.microtask(_bootstrap);
  }

  final Ref _ref;
  late final NativeMeshV2Transport _transport;
  late final MeshV2SyncEngine _engine;

  late final void Function(String messageId) _localWriteHook;
  late final void Function(String table, Map<String, dynamic> row)
  _localRowHook;

  StreamSubscription<MeshAdapterState>? _adapterSub;
  int _adapterListenerGeneration = 0;
  StreamSubscription<List<NodeProfile>>? _localProfilesSub;
  Timer? _neighborRefreshTimer;
  final StreamController<void> _presenceBump =
      StreamController<void>.broadcast();

  bool _meshSessionActive = false;
  bool _meshSessionReady = false;
  bool _scannerRecovering = false;
  int _scannerRecoverAttempt = 0;
  bool _scannerPowerCycled = false;
  String? _localNodeId;
  int? _lastLocalProfileTimestampMs;
  final Map<String, String> _nameById = <String, String>{};

  bool _pendingLocalWrite = false;
  String? _pendingLocalWriteMsgId;

  Future<Map<String, dynamic>> getTransportStats() =>
      _transport.getTransportStats();

  Map<String, dynamic> getTopologySnapshot() => _engine.getTopologySnapshot();

  Future<Map<String, dynamic>> runLinkBenchmark({
    required String peerNodeId,
    int pingCount = 20,
    int bulkBytes = 128 * 1024,
  }) => _transport.runLinkBenchmark(
    peerNodeId: peerNodeId,
    pingCount: pingCount,
    bulkBytes: bulkBytes,
  );

  void _handlePresenceChanged() {
    if (!mounted) return;
    _refreshNeighborClassification();
    _publishRadioFlags();
    if (!_presenceBump.isClosed) _presenceBump.add(null);
  }

  void _publishRadioFlags() {
    if (!mounted) return;
    final advertising =
        _meshSessionActive && state.adapterStatus == BleAdapterStatus.on;
    final connecting = false;
    if (connecting == state.radioMeshConnecting &&
        advertising == state.radioMeshAdvertising) {
      return;
    }
    state = state.copyWith(
      radioMeshConnecting: connecting,
      radioMeshAdvertising: advertising,
    );
  }

  void _refreshNeighborClassification() {
    if (!_meshSessionActive || !mounted) return;
    final direct = _engine.currentDirectNeighborIds.toSet();
    final self = _localNodeId;
    final indirect = <String>{};
    for (final neighbors in _engine.meshTopology.values) {
      for (final id in neighbors) {
        if (self != null && id == self) continue;
        if (!direct.contains(id)) indirect.add(id);
      }
    }
    final plan = _engine.currentTopologyPlan;
    if (plan != null) {
      for (final route in plan.indirectRoutes.values) {
        final id = route.nodeId;
        if (id != null && id.isNotEmpty && id != self && !direct.contains(id)) {
          indirect.add(id);
        }
      }
    }
    state = state.copyWith(
      directNeighborIds: direct,
      indirectNeighborIds: indirect,
    );
  }

  String? _findRoute(String targetId, Set<String> directNodes) {
    if (directNodes.contains(targetId)) return null;
    final plan = _engine.currentTopologyPlan;
    if (plan != null) {
      for (final route in plan.indirectRoutes.values) {
        if (route.nodeId == targetId && route.nextHopNodeId != null) {
          return route.nextHopNodeId;
        }
      }
    }
    for (final d in directNodes) {
      if (_engine.meshTopology[d]?.contains(targetId) == true) return d;
    }
    final visited = Set<String>.from(directNodes);
    final queue = directNodes.map((d) => MapEntry(d, d)).toList(growable: true);
    while (queue.isNotEmpty) {
      final curr = queue.removeAt(0);
      final neighbors = _engine.meshTopology[curr.key] ?? const <String>{};
      if (neighbors.contains(targetId)) return curr.value;
      for (final n in neighbors) {
        if (visited.add(n)) {
          queue.add(MapEntry(n, curr.value));
        }
      }
    }
    return null;
  }

  Stream<List<MeshNodeState>> watchActivePeers() async* {
    while (!_presenceBump.isClosed) {
      Timer? timer;
      try {
        final completer = Completer<void>();
        timer = Timer(const Duration(seconds: 1), () {
          if (!completer.isCompleted) completer.complete();
        });
        await Future.any([completer.future, _presenceBump.stream.first]);
      } catch (_) {
        break;
      } finally {
        timer?.cancel();
      }
      if (_presenceBump.isClosed) break;

      final now = DateTime.now();
      final self = _localNodeId;
      final nameById = Map<String, String>.from(_nameById);

      _engine.directSeenAt.removeWhere(
        (_, t) => now.difference(t).inSeconds > 85,
      );
      _engine.networkLastSeen.removeWhere(
        (_, t) => now.difference(t).inSeconds > 85,
      );

      final activeDirectNodes = _engine.currentDirectNeighborIds.toSet();
      final allUsers = <String>{
        ...activeDirectNodes,
        ..._engine.directSeenAt.keys,
        ..._engine.networkLastSeen.keys,
        ..._engine.peerMacById.keys,
      };
      if (self != null) allUsers.remove(self);

      final out = <MeshNodeState>[];
      for (final id in allUsers) {
        if (id.isEmpty || id == self) continue;
        final isDirectLive = activeDirectNodes.contains(id);
        final localTime = _engine.directSeenAt[id];
        final networkTime = _engine.networkLastSeen[id];
        final secondsSinceLocal = localTime != null
            ? now.difference(localTime).inSeconds
            : 9999;
        final secondsSinceNetwork = networkTime != null
            ? now.difference(networkTime).inSeconds
            : 9999;

        PeerStatus? status;
        if (isDirectLive || secondsSinceLocal <= 60) {
          status = PeerStatus.direct;
        } else if (secondsSinceNetwork <= 60) {
          status = _findRoute(id, activeDirectNodes) != null
              ? PeerStatus.indirect
              : PeerStatus.disconnected;
        } else if (secondsSinceLocal <= 75 ||
            secondsSinceNetwork <= 75 ||
            _engine.peerMacById.containsKey(id)) {
          status = PeerStatus.disconnected;
        }
        if (status == null) continue;

        var latestTime =
            localTime ?? networkTime ?? DateTime.fromMillisecondsSinceEpoch(0);
        if (networkTime != null && networkTime.isAfter(latestTime)) {
          latestTime = networkTime;
        }

        final name = nameById[id] ?? (id.length <= 8 ? id : id.substring(0, 8));
        final routeViaId = status == PeerStatus.indirect
            ? _findRoute(id, activeDirectNodes)
            : null;
        final routeViaName = routeViaId == null
            ? null
            : (nameById[routeViaId] ?? routeViaId);

        out.add(
          MeshNodeState(
            id: id,
            name: name,
            macAddress: _engine.peerMacById[id],
            status: status,
            lastSeen: latestTime,
            rssiDbm: _engine.peerRssiDbm[id],
            rssiSeenAt: _engine.peerRssiSeenAt[id],
            isTalking: _engine.isPeerTalking(id, now: now),
            meshCaughtUp: _engine.peerCaughtUp[id],
            routeViaId: routeViaId,
            routeViaName: routeViaName,
          ),
        );
      }

      out.sort((a, b) => a.name.compareTo(b.name));
      yield out;
    }
  }

  Future<void> _bootstrap() async {
    final outcome = await PermissionsHelper.requestAndroidBlePermissions();
    if (outcome != BlePermissionRequestResult.granted) {
      state = state.copyWith(
        adapterStatus: BleAdapterStatus.unauthorized,
        lastPermissionResult: outcome,
      );
      await refreshMeshHealth();
      return;
    }
    state = state.copyWith(lastPermissionResult: outcome);
    await _attachAdapterListener();
  }

  Future<void> _attachAdapterListener() async {
    final generation = ++_adapterListenerGeneration;
    await _adapterSub?.cancel();
    if (!mounted || generation != _adapterListenerGeneration) return;
    var observedState = false;
    _adapterSub = NativeBleRadio.instance.adapterStates.listen(
      (event) {
        observedState = true;
        _onAdapterState(event);
        unawaited(refreshMeshHealth());
      },
      onError: (Object error) {
        observedState = true;
        debugPrint('[MESH] Adapter stream error: $error');
        _onAdapterState(MeshAdapterState.unauthorized);
      },
    );
    final initial = await NativeBleRadio.instance.adapterState();
    if (!mounted || generation != _adapterListenerGeneration) return;
    if (!observedState) _onAdapterState(initial);
    unawaited(refreshMeshHealth());
  }

  void _onAdapterState(MeshAdapterState value) {
    final wasOn = state.adapterStatus == BleAdapterStatus.on;
    final next = _mapAdapterState(value);
    state = state.copyWith(adapterStatus: next);
    final isOn = next == BleAdapterStatus.on;
    if (isOn && !wasOn) {
      unawaited(_startMeshSession());
    } else if (!isOn && wasOn) {
      unawaited(
        _stopMeshSession(stopForegroundService: next != BleAdapterStatus.off),
      );
    }
    _publishRadioFlags();
  }

  static BleAdapterStatus _mapAdapterState(MeshAdapterState value) {
    switch (value) {
      case MeshAdapterState.on:
        return BleAdapterStatus.on;
      case MeshAdapterState.off:
      case MeshAdapterState.turningOff:
      case MeshAdapterState.unavailable:
        return BleAdapterStatus.off;
      case MeshAdapterState.unauthorized:
        return BleAdapterStatus.unauthorized;
      case MeshAdapterState.unknown:
      case MeshAdapterState.turningOn:
        return BleAdapterStatus.unknown;
    }
  }

  Future<void> _startMeshSession() async {
    if (_meshSessionActive || state.adapterStatus != BleAdapterStatus.on) {
      return;
    }
    _meshSessionActive = true;
    _meshSessionReady = false;
    _scannerRecoverAttempt = 0;
    _scannerPowerCycled = false;
    state = state.copyWith(
      discoveredNodeIds: const <String>{},
      directNeighborIds: const <String>{},
      indirectNeighborIds: const <String>{},
      scannerHealthy: true,
      scannerStalled: false,
    );

    try {
      final myId = await _ref.read(myNodeIdProvider.future);
      _localNodeId = myId;
      await _transport.startForegroundService();
      await _engine.start(myId);
      await _engine.startScanning();
      await _attachProfileWatcher(myId);
      _publishRadioFlags();
      _refreshNeighborClassification();
      _neighborRefreshTimer?.cancel();
      _neighborRefreshTimer = Timer.periodic(
        const Duration(seconds: 2),
        (_) => _refreshNeighborClassification(),
      );
      _meshSessionReady = true;
      if (_pendingLocalWrite) {
        final msgId = _pendingLocalWriteMsgId;
        _pendingLocalWrite = false;
        _pendingLocalWriteMsgId = null;
        onLocalDatabaseWrite(messageId: msgId, source: 'deferred');
      }
    } catch (e, st) {
      debugPrint('🔥 [MESH-V2] _startMeshSession failed: $e\n$st');
      _meshSessionActive = false;
      _meshSessionReady = false;
      await _engine.stop();
      await _transport.stopForegroundService();
      _neighborRefreshTimer?.cancel();
      _neighborRefreshTimer = null;
      await _localProfilesSub?.cancel();
      _localProfilesSub = null;
      _publishRadioFlags();
    }
  }

  Future<void> _attachProfileWatcher(String myId) async {
    await _localProfilesSub?.cancel();
    _lastLocalProfileTimestampMs = null;
    final db = await _ref.read(databaseProvider.future);
    _localProfilesSub = db.watchNodeProfiles().listen((profiles) {
      if (!_meshSessionActive) return;
      _nameById
        ..clear()
        ..addAll({
          for (final p in profiles)
            if (p.displayName.trim().isNotEmpty) p.nodeId: p.displayName.trim(),
        });
      for (final p in profiles) {
        if (p.nodeId == myId) {
          final tsMs = p.timestamp.toInt();
          if (_lastLocalProfileTimestampMs != null &&
              _lastLocalProfileTimestampMs != tsMs) {
            onLocalDatabaseWrite(source: 'profile_update');
          }
          _lastLocalProfileTimestampMs = tsMs;
          break;
        }
      }
    });
  }

  void _onPeerDiscovered(String peerId) {
    if (!mounted) return;
    if (state.scannerStalled || _scannerRecoverAttempt != 0) {
      _scannerRecoverAttempt = 0;
      _scannerPowerCycled = false;
      state = state.copyWith(scannerStalled: false, scannerHealthy: true);
    }
    if (peerId == _localNodeId) return;
    final ids = Set<String>.from(state.discoveredNodeIds)..add(peerId);
    state = state.copyWith(discoveredNodeIds: ids);
  }

  void _handleScannerError(String error) {
    debugPrint('🚨 [MESH-V2] Scanner error: $error');
    if (!mounted) return;
    state = state.copyWith(scannerHealthy: false);
    if (_meshSessionActive && !_scannerRecovering) {
      _handleScannerStalled();
    }
  }

  void _handleScannerStalled() {
    if (!mounted) return;
    if (state.scannerHealthy && !state.scannerStalled) {
      state = state.copyWith(scannerStalled: true);
    }
    if (!_meshSessionActive || _scannerRecovering) return;
    if (_scannerRecoverAttempt >= 2 && !_scannerPowerCycled) {
      _scannerRecovering = true;
      unawaited(() async {
        try {
          _scannerPowerCycled = true;
          await powerCycleBluetooth();
          _scannerRecoverAttempt = 0;
        } finally {
          _scannerRecovering = false;
        }
      }());
      return;
    }
    if (_scannerRecoverAttempt >= 2) return;

    _scannerRecovering = true;
    unawaited(() async {
      try {
        await Future<void>.delayed(
          Duration(milliseconds: 1500 * (1 << _scannerRecoverAttempt)),
        );
        await _engine.stopScanning();
        await Future<void>.delayed(const Duration(milliseconds: 400));
        await _engine.startScanning();
        _scannerRecoverAttempt++;
      } catch (e) {
        debugPrint('⚠️ [MESH-V2] Scanner recovery failed: $e');
        _scannerRecoverAttempt++;
      } finally {
        _scannerRecovering = false;
      }
    }());
  }

  void onLocalRowWritten(String table, Map<String, dynamic> row) {
    if (!_meshSessionActive || !_meshSessionReady) {
      _pendingLocalWrite = true;
      _pendingLocalWriteMsgId = row['msg_id']?.toString();
      return;
    }
    _engine.onLocalRowWritten(table, row);
  }

  void onLocalDatabaseWrite({
    String? messageId,
    String source = 'local_write',
    String? excludePeerId,
  }) {
    if (!_meshSessionActive || !_meshSessionReady) {
      _pendingLocalWrite = true;
      _pendingLocalWriteMsgId = messageId;
      return;
    }
    _engine.onLocalDatabaseWrite(messageId: messageId, source: source);
  }

  Future<void> resetRadio() async {
    await _stopMeshSession(stopForegroundService: false);
    state = state.copyWith(scannerHealthy: true, scannerStalled: false);
    await _startMeshSession();
  }

  Future<void> powerCycleBluetooth() async {
    await _stopMeshSession(stopForegroundService: false);
    await _transport.forceToggleBluetooth();
    await Future<void>.delayed(const Duration(seconds: 4));
    state = state.copyWith(scannerHealthy: true, scannerStalled: false);
    await _startMeshSession();
  }

  Future<void> refreshMeshHealth() async {
    final report = await PermissionsHelper.checkMeshHealth();
    final adapter = await NativeBleRadio.instance.adapterState();
    if (!mounted) return;
    final statusMap = <String, String>{};
    report.permissions.forEach((perm, status) {
      statusMap[perm.toString().split('.').last] =
          status.toString().split('.').last;
    });
    state = state.copyWith(
      locationServicesEnabled: report.locationServicesEnabled,
      bluetoothHardwareEnabled: adapter == MeshAdapterState.on,
      permissionStatuses: statusMap,
    );
  }

  Future<BlePermissionRequestResult> retryAndroidPermissions() async {
    final outcome = await PermissionsHelper.requestAndroidBlePermissions();
    await refreshMeshHealth();
    if (outcome != BlePermissionRequestResult.granted) {
      state = state.copyWith(
        adapterStatus: BleAdapterStatus.unauthorized,
        lastPermissionResult: outcome,
      );
      await _adapterSub?.cancel();
      _adapterListenerGeneration++;
      _adapterSub = null;
      await _stopMeshSession();
      return outcome;
    }
    state = state.copyWith(lastPermissionResult: outcome);
    await _attachAdapterListener();
    return outcome;
  }

  Future<void> promptOpenSettings() => PermissionsHelper.openApplicationSettings();

  Future<void> promptEnableBluetooth() async {
    try {
      await NativeBleRadio.instance.turnOn();
    } catch (_) {}
  }

  Future<void> startAdvertising() async {
    await _engine.resetAndRestartAdvertising();
    _publishRadioFlags();
  }

  Future<void> resetTransportAndAdvertise() async {
    await _engine.resetAndRestartAdvertising();
    _publishRadioFlags();
  }

  Future<void> startScanning() async {
    await _engine.startScanning();
    _publishRadioFlags();
  }

  Future<void> stopScanning() async {
    await _engine.stopScanning();
    _publishRadioFlags();
  }

  Future<void> stopNetwork() => _stopMeshSession();

  Future<void> _stopMeshSession({bool stopForegroundService = true}) async {
    _meshSessionActive = false;
    _meshSessionReady = false;
    _localNodeId = null;
    _neighborRefreshTimer?.cancel();
    _neighborRefreshTimer = null;
    await _localProfilesSub?.cancel();
    _localProfilesSub = null;
    await _engine.stop();
    if (stopForegroundService) {
      await _transport.stopForegroundService();
    } else {
      await _transport.setForegroundServiceActive(false);
    }
    if (mounted) {
      state = state.copyWith(
        directNeighborIds: const <String>{},
        indirectNeighborIds: const <String>{},
      );
    }
    _publishRadioFlags();
  }

  @override
  void dispose() {
    _adapterListenerGeneration++;
    _meshSessionActive = false;
    _meshSessionReady = false;
    if (identical(onLocalCrdtWrite, _localWriteHook)) {
      onLocalCrdtWrite = null;
    }
    if (identical(onLocalCrdtRowWritten, _localRowHook)) {
      onLocalCrdtRowWritten = null;
    }
    _neighborRefreshTimer?.cancel();
    unawaited(_adapterSub?.cancel());
    unawaited(_localProfilesSub?.cancel());
    _presenceBump.close();
    unawaited(_engine.stop());
    super.dispose();
  }
}

/// Global Bluetooth mesh network / adapter state.
final bleNetworkProvider =
    StateNotifierProvider<BleNetworkNotifier, BleNetworkState>(
      (ref) => BleNetworkNotifier(ref),
    );

class MeshNodeState {
  const MeshNodeState({
    required this.id,
    required this.name,
    this.macAddress,
    required this.status,
    required this.lastSeen,
    this.rssiDbm,
    this.rssiSeenAt,
    this.isTalking = false,
    this.meshCaughtUp,
    this.routeViaId,
    this.routeViaName,
  });

  final String id;
  final String name;
  final String? macAddress;
  final PeerStatus status;
  final DateTime lastSeen;
  final int? rssiDbm;
  final DateTime? rssiSeenAt;
  final bool isTalking;
  final bool? meshCaughtUp;
  final String? routeViaId;
  final String? routeViaName;
}

final activePeersProvider = StreamProvider<List<MeshNodeState>>((ref) async* {
  final notifier = ref.watch(bleNetworkProvider.notifier);
  yield* notifier.watchActivePeers();
});

enum PeerStatus { direct, indirect, disconnected }
