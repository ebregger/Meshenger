import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart' show debugPrint;

import 'api_service.dart';
import 'benchmark_trace.dart';
import 'database_service.dart';
import 'mesh_catchup.dart';
import 'mesh_v2_codec.dart';
import 'mesh_v2_transport.dart';
import 'native_ble_radio.dart';

class V2ActiveLink {
  V2ActiveLink({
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
  String? peerNodeId;
  String? peerNodeKeyHex;
}

class _ScannedPeer {
  _ScannedPeer({
    required this.nodeKeyHex,
    required this.macAddress,
    required this.rssi,
    required this.seenAt,
    required this.firstSeenAt,
    required this.dbHash64,
    required this.l2capPsm,
    required this.caps,
  });

  final String nodeKeyHex;
  String macAddress;
  int rssi;
  DateTime seenAt;
  DateTime firstSeenAt;
  int dbHash64;
  int l2capPsm;
  int caps;
  String? resolvedNodeId;
  int connectFailures = 0;
  DateTime nextConnectAttemptAt = DateTime.fromMillisecondsSinceEpoch(0);
}

class _PeerSyncState {
  int? remoteDbHash64;
  int? remoteDeepHash64;
  Map<String, String> remoteVector = <String, String>{};
  List<int>? remoteWindowBuckets;
  List<int>? remoteDeepBuckets;

  bool bulkInFlight = false;
  bool bulkPending = false;
  int? activeBulkBatchId;
  DateTime? activeBulkSentAt;
  int noProgressRounds = 0;
  int? lastNoProgressSignature;
  bool sentDeepBucketsForCurrentHash = false;

  /// Pending `LIVE_PUSH` batchId -> list of messageIds awaiting `LIVE_ACK`.
  final Map<int, List<String>> pendingLiveBatches = <int, List<String>>{};

  /// Bounded LRU of message IDs already sent to or received from this peer.
  final LinkedHashSet<String> knownMsgIds = LinkedHashSet<String>();
  static const int maxKnownMsgIds = 2048;

  void rememberMsgId(String id) {
    if (id.isEmpty) return;
    knownMsgIds.remove(id);
    knownMsgIds.add(id);
    while (knownMsgIds.length > maxKnownMsgIds) {
      knownMsgIds.remove(knownMsgIds.first);
    }
  }
}

/// High-throughput, low-latency v2 mesh synchronization engine built over
/// persistent full-duplex Bluetooth links (Classic EDR / BLE L2CAP CoC / 2M PHY GATT).
class MeshV2SyncEngine {
  MeshV2SyncEngine({
    required this.transport,
    required this.getDatabase,
    this.onPresenceChanged,
    this.onMessagesRelayed,
    this.onPeerDiscovered,
    this.onMeshStopRequested,
    this.onScannerError,
    this.onScannerStalled,
  });

  final MeshV2TransportClient transport;
  final Future<DatabaseService> Function() getDatabase;
  final void Function()? onPresenceChanged;
  final void Function(String peerId, List<String> messageIds)?
  onMessagesRelayed;
  final void Function(String peerId)? onPeerDiscovered;
  final void Function()? onMeshStopRequested;
  final void Function(String error)? onScannerError;
  final void Function()? onScannerStalled;

  static const int bulkPageRows = 256;
  static const int maxCompressedBulkBytes = 48 * 1024;
  static const Duration antiEntropyInterval = Duration(seconds: 15);
  static const Duration fallbackDialGrace = Duration(seconds: 6);
  static const Duration legacyFallbackDialGrace = Duration(seconds: 15);
  static const Duration advertHashDebounceDelay = Duration(milliseconds: 300);
  static const Duration scanSettleDelay = Duration(seconds: 8);
  static const Duration scanSwitchCooldown = Duration(seconds: 4);
  static const Duration liveAckHashThrottle = Duration(milliseconds: 400);

  String? _localNodeId;
  V2TransportCapabilities? _localCaps;
  bool _running = false;
  int _nextBatchId = 1;

  StreamSubscription<V2TransportEvent>? _transportSub;
  StreamSubscription<List<MeshScanResult>>? _scanSub;
  Timer? _antiEntropyTimer;
  Timer? _scanWatchdogTimer;
  Timer? _scanModeTimer;
  Timer? _advertHashTimer;
  DateTime? _lastScanResultAt;
  DateTime? _scanStartedAt;
  DateTime? _lastScanModeSwitchAt;
  DateTime _lastLiveAckHashAt = DateTime.fromMillisecondsSinceEpoch(0);
  bool _scanBalanced = false;
  int? _lastAdvertisedHash64;

  final Map<String, V2ActiveLink> _linksById = <String, V2ActiveLink>{};
  final Map<String, String> _linkIdByPeer = <String, String>{};
  final Map<String, _ScannedPeer> _scannedByKey = <String, _ScannedPeer>{};
  final Map<String, String> _nodeKeyByPeerId = <String, String>{};
  final Map<String, _PeerSyncState> _peerSync = <String, _PeerSyncState>{};
  final LinkedHashSet<String> _recentSeenMsgIds = LinkedHashSet<String>();
  static const int _maxRecentSeenMsgIds = 4096;

  // Presence & topology state exposed to UI and `/peers` API.
  final Map<String, DateTime> directSeenAt = <String, DateTime>{};
  final Map<String, DateTime> networkLastSeen = <String, DateTime>{};
  final Map<String, Set<String>> meshTopology = <String, Set<String>>{};
  final Map<String, String> peerMacById = <String, String>{};
  final Map<String, int> peerRssiDbm = <String, int>{};
  final Map<String, DateTime> peerRssiSeenAt = <String, DateTime>{};
  final Map<String, bool> peerCaughtUp = <String, bool>{};
  final Map<String, ({int hash, int observedAtMs})> peerObservedHash =
      <String, ({int hash, int observedAtMs})>{};
  final Map<String, DateTime> lastActivityAtByPeer = <String, DateTime>{};

  bool get isRunning => _running;
  String? get localNodeId => _localNodeId;
  V2TransportCapabilities? get localCaps => _localCaps;
  int get activeLinkCount => _linksById.length;
  bool get hasConnectedPeers => _linkIdByPeer.isNotEmpty;

  bool isPeerTalking(String peerId, {DateTime? now}) {
    final last = lastActivityAtByPeer[peerId];
    if (last == null) return false;
    return (now ?? DateTime.now()).difference(last) <
        const Duration(milliseconds: 1500);
  }

  List<String> get currentDirectNeighborIds {
    final now = DateTime.now();
    final ids = <String>{
      ..._linkIdByPeer.keys,
      for (final e in directSeenAt.entries)
        if (now.difference(e.value).inSeconds <= 60) e.key,
    };
    if (_localNodeId != null) ids.remove(_localNodeId);
    final sorted = ids.toList(growable: false)..sort();
    return sorted;
  }

  Future<V2TransportCapabilities> start(String myNodeId) async {
    _localNodeId = myNodeId;
    _running = true;
    _clearSessionState();

    final db = await getDatabase();
    final hashBytes = await db.getDatabaseHashBytes();
    _lastAdvertisedHash64 = await db.getDatabaseHash();

    await _transportSub?.cancel();
    _transportSub = transport.events.listen(_handleTransportEvent);

    final caps = await transport.startTransport(
      nodeId: myNodeId,
      dbHashBytes: hashBytes,
    );
    _localCaps = caps;
    debugPrint(
      '⚡ [V2] Transport started key=${caps.nodeKeyHex} psm=${caps.l2capPsm} '
      '2M=${caps.supports2mPhy} L2CAP=${caps.supportsL2capCoc} '
      'EDR=${caps.supportsClassicEdr} sdk=${caps.sdkInt}',
    );

    db.onDeepDigestReady = () => _onDeepDigestReady();
    db.scheduleDeepDigest();

    _antiEntropyTimer?.cancel();
    _antiEntropyTimer = Timer.periodic(
      antiEntropyInterval,
      (_) => unawaited(_runAntiEntropyTick()),
    );

    return caps;
  }

  Future<void> startScanning({bool balanced = false}) async {
    if (!_running) return;
    await _scanSub?.cancel();
    _scanWatchdogTimer?.cancel();
    _scanModeTimer?.cancel();
    _scanModeTimer = null;

    _scanSub = NativeBleRadio.instance.scanResults.listen(
      _handleScanResults,
      onError: (Object error) {
        debugPrint('⚠️ [V2-SCAN] stream error: $error');
        onScannerError?.call(error.toString());
      },
    );

    for (var attempt = 1; attempt <= 3; attempt++) {
      try {
        await NativeBleRadio.instance.stopScan();
        if (attempt > 1) {
          await Future<void>.delayed(Duration(milliseconds: 400 * attempt));
        }
        await NativeBleRadio.instance.startScan(balanced: balanced);
        _scanBalanced = balanced;
        _lastScanModeSwitchAt = DateTime.now();
        _scanStartedAt = DateTime.now();
        _lastScanResultAt = null;
        _scanWatchdogTimer = Timer.periodic(const Duration(seconds: 10), (_) {
          if (!_running || _linkIdByPeer.isNotEmpty) return;
          final last = _lastScanResultAt ?? _scanStartedAt;
          if (last != null && DateTime.now().difference(last).inSeconds > 15) {
            onScannerStalled?.call();
          }
        });
        if (!balanced && _linkIdByPeer.isNotEmpty) {
          _scheduleBalancedScanTransition();
        }
        return;
      } catch (e) {
        debugPrint('⚠️ [V2-SCAN] start attempt $attempt failed: $e');
        if (attempt == 3) {
          onScannerError?.call(e.toString());
        }
      }
    }
  }

  void _scheduleBalancedScanTransition() {
    if (!_running || _scanSub == null || _scanBalanced) return;
    _scanModeTimer?.cancel();
    _scanModeTimer = Timer(scanSettleDelay, () {
      _scanModeTimer = null;
      if (!_running || _scanSub == null || _scanBalanced) return;
      if (_linkIdByPeer.isEmpty) return;
      final last = _lastScanModeSwitchAt;
      if (last != null && DateTime.now().difference(last) < scanSwitchCooldown) {
        return;
      }
      unawaited(_switchScanMode(balanced: true));
    });
  }

  void _requestLowLatencyScanIfNeeded() {
    _scanModeTimer?.cancel();
    _scanModeTimer = null;
    if (!_running || _scanSub == null || !_scanBalanced) return;
    final last = _lastScanModeSwitchAt;
    if (last != null && DateTime.now().difference(last) < scanSwitchCooldown) {
      return;
    }
    unawaited(_switchScanMode(balanced: false));
  }

  Future<void> _switchScanMode({required bool balanced}) async {
    if (!_running || _scanSub == null || _scanBalanced == balanced) return;
    try {
      await NativeBleRadio.instance.startScan(balanced: balanced);
      _scanBalanced = balanced;
      _lastScanModeSwitchAt = DateTime.now();
      debugPrint(
        '📡 [V2-SCAN] Switched to ${balanced ? "BALANCED (steady-state)" : "LOW_LATENCY (discovery)"}',
      );
    } catch (e) {
      debugPrint('⚠️ [V2-SCAN] mode switch failed: $e');
    }
  }

  Future<void> stopScanning() async {
    _scanWatchdogTimer?.cancel();
    _scanWatchdogTimer = null;
    _scanModeTimer?.cancel();
    _scanModeTimer = null;
    final wasScanning = _scanSub != null;
    await _scanSub?.cancel();
    _scanSub = null;
    _scanBalanced = false;
    if (wasScanning) {
      await NativeBleRadio.instance.stopScan();
    }
  }

  Future<void> resetAndRestartAdvertising() async {
    final myId = _localNodeId;
    await transport.resetTransport();
    _linksById.clear();
    _linkIdByPeer.clear();
    _peerSync.clear();
    _scannedByKey.clear();
    _scanModeTimer?.cancel();
    _scanModeTimer = null;
    if (myId != null && _running) {
      final db = await getDatabase();
      final hashBytes = await db.getDatabaseHashBytes();
      _lastAdvertisedHash64 = await db.getDatabaseHash();
      _localCaps = await transport.startTransport(
        nodeId: myId,
        dbHashBytes: hashBytes,
      );
      _requestLowLatencyScanIfNeeded();
    }
    onPresenceChanged?.call();
  }

  Future<void> stop() async {
    _running = false;
    _antiEntropyTimer?.cancel();
    _antiEntropyTimer = null;
    _advertHashTimer?.cancel();
    _advertHashTimer = null;
    await stopScanning();
    await _transportSub?.cancel();
    _transportSub = null;
    await transport.resetTransport();
    _clearSessionState();
  }

  void _clearSessionState() {
    _linksById.clear();
    _linkIdByPeer.clear();
    _scannedByKey.clear();
    _nodeKeyByPeerId.clear();
    _peerSync.clear();
    _recentSeenMsgIds.clear();
    directSeenAt.clear();
    networkLastSeen.clear();
    meshTopology.clear();
    peerMacById.clear();
    peerRssiDbm.clear();
    peerRssiSeenAt.clear();
    peerCaughtUp.clear();
    peerObservedHash.clear();
    lastActivityAtByPeer.clear();
  }

  /// Zero-query hot path: immediately broadcasts a single newly written CRDT row
  /// in compact binary (~95-135B) to all connected peers in parallel.
  void onLocalRowWritten(String table, Map<String, dynamic> row) {
    if (!_running) return;
    final msgId = table == 'messages' ? row['msg_id']?.toString() : null;
    if (msgId != null && msgId.isNotEmpty) {
      _rememberRecentMsgId(msgId);
      traceBenchmarkMessage(msgId, 'SYNC_REQUESTED', fields: {'SOURCE': 'v2_row'});
    }
    _markAllPeersBehind();
    _scheduleAdvertHashRefresh();

    if (_linkIdByPeer.isEmpty) return;

    final batchId = _nextBatchId++;
    final changeset = <String, dynamic>{
      table: <Map<String, dynamic>>[row],
    };
    final frame = MeshV2Codec.encodeLivePush(
      batchId: batchId,
      changeset: changeset,
    );
    unawaited(_broadcastLiveFrame(frame, batchId, msgId == null ? const [] : [msgId]));
  }

  /// Fallback hook for writes that don't supply a direct row (profiles, clears, notices).
  void onLocalDatabaseWrite({String? messageId, String source = 'local_write'}) {
    if (!_running) return;
    if (messageId != null && messageId.isNotEmpty) {
      traceBenchmarkMessage(
        messageId,
        'SYNC_REQUESTED',
        fields: {'SOURCE': source},
      );
    }
    _markAllPeersBehind();
    _scheduleAdvertHashRefresh();
    if (_linkIdByPeer.isEmpty) return;

    unawaited(() async {
      final db = await getDatabase();
      final newest = await db.getNewestRowsChangeset(maxRows: 4);
      final msgIds = benchmarkMessageIds(newest);
      for (final id in msgIds) {
        _rememberRecentMsgId(id);
      }
      if (newest.isNotEmpty) {
        final batchId = _nextBatchId++;
        final frame = MeshV2Codec.encodeLivePush(
          batchId: batchId,
          changeset: newest,
        );
        await _broadcastLiveFrame(frame, batchId, msgIds);
      }
      // Also announce fresh sync state (covers deletions/tombstones cleanly).
      for (final peerId in List<String>.of(_linkIdByPeer.keys)) {
        unawaited(_sendSyncStateToPeer(peerId, includeDeepBuckets: false));
      }
    }());
  }

  Future<void> _broadcastLiveFrame(
    Uint8List frame,
    int batchId,
    List<String> messageIds, {
    Set<String> excludePeerIds = const <String>{},
  }) async {
    final sentPeers = await transport.broadcastFrame(
      payload: frame,
      excludePeerIds: excludePeerIds,
      highPriority: true,
    );
    final now = DateTime.now();
    for (final peerId in sentPeers) {
      lastActivityAtByPeer[peerId] = now;
      final state = _peerSync.putIfAbsent(peerId, _PeerSyncState.new);
      if (messageIds.isNotEmpty) {
        state.pendingLiveBatches[batchId] = messageIds;
        for (final id in messageIds) {
          state.rememberMsgId(id);
        }
      }
    }
  }

  void _handleScanResults(List<MeshScanResult> results) {
    if (!_running) return;
    if (results.isNotEmpty) {
      _lastScanResultAt = DateTime.now();
    }
    final localCaps = _localCaps;
    if (localCaps == null) return;
    final localKey = localCaps.nodeKeyHex;
    final localTag = localKey.length >= 8 ? localKey.substring(0, 8) : localKey;
    final ownMacUpper = localCaps.ownAddress.toUpperCase();
    final now = DateTime.now();

    for (final r in results) {
      if (now.difference(r.seenAt).inSeconds > 6) continue;
      if (ownMacUpper.isNotEmpty &&
          ownMacUpper != '02:00:00:00:00:00' &&
          r.macAddress.toUpperCase() == ownMacUpper) {
        continue;
      }

      final adv = MeshV2Advert.parse(r);
      if (adv == null) continue;
      if (adv.primaryTagHex != null && adv.primaryTagHex == localTag) {
        continue;
      }
      if (!adv.hasV2Payload) continue;
      final remoteKey = adv.nodeKeyHex!;
      if (remoteKey == localKey) continue;

      final existing = _scannedByKey[remoteKey];
      final peer = existing ??
          _ScannedPeer(
            nodeKeyHex: remoteKey,
            macAddress: adv.macAddress,
            rssi: adv.rssi,
            seenAt: adv.seenAt,
            firstSeenAt: now,
            dbHash64: adv.dbHash64!,
            l2capPsm: adv.l2capPsm,
            caps: adv.caps,
          );
      if (existing != null) {
        if (existing.macAddress != adv.macAddress) {
          // Peer rotated RPA or restarted — reset backoff immediately.
          existing.connectFailures = 0;
          existing.nextConnectAttemptAt = DateTime.fromMillisecondsSinceEpoch(0);
        }
        existing.macAddress = adv.macAddress;
        existing.rssi = adv.rssi;
        existing.seenAt = adv.seenAt;
        existing.dbHash64 = adv.dbHash64!;
        existing.l2capPsm = adv.l2capPsm;
        existing.caps = adv.caps;
      } else {
        _scannedByKey[remoteKey] = peer;
      }

      final resolvedPeerId = peer.resolvedNodeId;
      if (resolvedPeerId != null) {
        directSeenAt[resolvedPeerId] = now;
        networkLastSeen[resolvedPeerId] = now;
        peerMacById[resolvedPeerId] = adv.macAddress;
        peerRssiDbm[resolvedPeerId] = adv.rssi;
        peerRssiSeenAt[resolvedPeerId] = adv.seenAt;
        _recordObservedHash(resolvedPeerId, adv.dbHash64!);
      }

      _maybeConnectScannedPeer(peer, adv, now);
    }
  }

  void _maybeConnectScannedPeer(
    _ScannedPeer peer,
    MeshV2Advert adv,
    DateTime now,
  ) {
    final localCaps = _localCaps;
    if (localCaps == null) return;
    if (adv.slotsFull) return;

    // Empirically on Android 9-17, our Pipelined 2M PHY 495B-DLE 32-pkt GATT channel
    // beats AOSP's 10-credit L2CAP CoC (~85+ KB/s vs ~48 KB/s) and avoids an extra
    // companion GATT ACL; Classic EDR RFCOMM (rank 3) still auto-upgrades bonded phones.
    const preferredBearer = MeshV2Advert.bearerGatt;

    // Check if we already have an active link of equal or better rank to this peer.
    final activeLink = _findActiveLinkForKey(peer.nodeKeyHex, peer.resolvedNodeId);
    if (activeLink != null && activeLink.bearerRank >= preferredBearer) {
      return;
    }

    final elected = MeshV2Advert.shouldInitiate(
      localNodeKeyHex: localCaps.nodeKeyHex,
      remoteNodeKeyHex: peer.nodeKeyHex,
      localSupportsL2cap: localCaps.supportsL2capCoc,
      remoteSupportsL2cap: adv.supportsL2cap,
    );
    final grace = (!localCaps.supportsL2capCoc && adv.supportsL2cap)
        ? legacyFallbackDialGrace
        : fallbackDialGrace;
    final allowFallback =
        !elected &&
        activeLink == null &&
        now.difference(peer.firstSeenAt) >= grace;
    if (!elected && !allowFallback) return;
    if (now.isBefore(peer.nextConnectAttemptAt)) return;

    final backoffMs = min(300 * (1 << peer.connectFailures.clamp(0, 4)), 3000);
    peer.nextConnectAttemptAt = now.add(Duration(milliseconds: backoffMs));

    unawaited(
      transport.connectPeer(
        macAddress: peer.macAddress,
        peerNodeKeyHex: peer.nodeKeyHex,
        l2capPsm: adv.l2capPsm,
        bearerRank: preferredBearer,
      ),
    );
  }

  V2ActiveLink? _findActiveLinkForKey(String nodeKeyHex, String? peerId) {
    if (peerId != null) {
      final linkId = _linkIdByPeer[peerId];
      if (linkId != null) return _linksById[linkId];
    }
    for (final link in _linksById.values) {
      if (link.peerNodeKeyHex == nodeKeyHex) return link;
    }
    return null;
  }

  void _handleTransportEvent(V2TransportEvent event) {
    if (!_running) return;
    switch (event) {
      case V2MeshStopRequestedEvent():
        onMeshStopRequested?.call();
      case V2TransportResetEvent():
        _linksById.clear();
        _linkIdByPeer.clear();
        _peerSync.clear();
        onPresenceChanged?.call();
      case V2ConnectFailedEvent():
        final sp = _scannedByKey[event.peerNodeKeyHex];
        if (sp != null) {
          sp.connectFailures = (sp.connectFailures + 1).clamp(0, 8);
          final delayMs = min(250 * (1 << sp.connectFailures.clamp(0, 4)), 2500);
          sp.nextConnectAttemptAt = DateTime.now().add(
            Duration(milliseconds: delayMs),
          );
        }
      case V2LinkUpEvent():
        final link = V2ActiveLink(
          linkId: event.linkId,
          macAddress: event.macAddress,
          bearer: event.bearer,
          bearerRank: event.bearerRank,
          isOutbound: event.isOutbound,
          mtu: event.mtu,
          txPhy: event.txPhy,
          rxPhy: event.rxPhy,
        );
        _linksById[link.linkId] = link;
        unawaited(_sendHelloOnLink(link.linkId));
        _scheduleBalancedScanTransition();
      case V2LinkDownEvent():
        final removed = _linksById.remove(event.linkId);
        final peerId = event.peerNodeId.isNotEmpty
            ? event.peerNodeId
            : removed?.peerNodeId;
        if (peerId != null &&
            peerId.isNotEmpty &&
            _linkIdByPeer[peerId] == event.linkId) {
          _linkIdByPeer.remove(peerId);
          final sync = _peerSync[peerId];
          if (sync != null) {
            sync.bulkInFlight = false;
            sync.bulkPending = false;
            sync.activeBulkBatchId = null;
          }
          final keyHex = _nodeKeyByPeerId[peerId];
          if (keyHex != null) {
            final sp = _scannedByKey[keyHex];
            if (sp != null) {
              sp.firstSeenAt = DateTime.now();
              sp.connectFailures = 0;
              sp.nextConnectAttemptAt = DateTime.now().add(
                const Duration(milliseconds: 250),
              );
            }
          }
        }
        // Immediately wake scanner to LOW_LATENCY on ANY link drop so a restarted peer
        // is re-discovered within milliseconds instead of waiting on BALANCED scan windows.
        _requestLowLatencyScanIfNeeded();
        onPresenceChanged?.call();
      case V2FrameEvent():
        if (ApiService.ignoreMac != null &&
            event.macAddress == ApiService.ignoreMac) {
          return;
        }
        if (ApiService.dropRate > 0 &&
            Random().nextDouble() < ApiService.dropRate) {
          return;
        }
        unawaited(_handleIncomingFrame(event));
    }
  }

  Future<void> _sendHelloOnLink(String linkId) async {
    final myId = _localNodeId;
    if (myId == null || !_running) return;
    final db = await getDatabase();
    final dbHash = await db.getDatabaseHash();
    final vector = await db.getVersionVector();
    final windowBuckets = await db.getBucketFingerprintBlob();
    final deep = db.freshDeepDigest;
    final frame = MeshV2Codec.encodeHello(
      senderId: myId,
      dbHash64: dbHash,
      deepHash64: deep?.hash ?? 0,
      neighbors: currentDirectNeighborIds,
      versionVector: vector,
      windowBuckets: windowBuckets,
      deepBuckets: null,
    );
    await transport.sendFrame(
      linkId: linkId,
      payload: frame,
      highPriority: true,
    );
  }

  Future<void> _handleIncomingFrame(V2FrameEvent event) async {
    final V2Frame decoded;
    try {
      decoded = MeshV2Codec.decodeFrame(event.payload);
    } catch (e) {
      debugPrint('⚠️ [V2] Dropped invalid frame from ${event.macAddress}: $e');
      return;
    }

    final link = _linksById[event.linkId];
    switch (decoded) {
      case V2HelloFrame():
        await _onHelloFrame(event, link, decoded);
      case V2LivePushFrame():
        await _onLivePushFrame(event, link, decoded);
      case V2LiveAckFrame():
        await _onLiveAckFrame(event, link, decoded);
      case V2SyncStateFrame():
        await _onSyncStateFrame(event, link, decoded);
      case V2BulkBatchFrame():
        await _onBulkBatchFrame(event, link, decoded);
      case V2BulkAckFrame():
        await _onBulkAckFrame(event, link, decoded);
      case V2GossipFrame():
        await _onGossipFrame(event, link, decoded);
    }
  }

  Future<void> _onHelloFrame(
    V2FrameEvent event,
    V2ActiveLink? link,
    V2HelloFrame hello,
  ) async {
    final peerId = hello.senderId;
    if (peerId.isEmpty || peerId == _localNodeId) return;

    final kept = await transport.bindLinkPeer(
      linkId: event.linkId,
      peerNodeId: peerId,
    );
    if (!kept) return;

    final now = DateTime.now();
    if (link != null) {
      link.peerNodeId = peerId;
      _linkIdByPeer[peerId] = link.linkId;
    }
    directSeenAt[peerId] = now;
    networkLastSeen[peerId] = now;
    peerMacById[peerId] = event.macAddress;
    lastActivityAtByPeer[peerId] = now;

    // Bind scan entry to full nodeId via exact SHA-256 nodeKeyHex (survives Android RPA rotation!).
    final peerKeyHex = await _computeNodeKeyHex(peerId);
    _nodeKeyByPeerId[peerId] = peerKeyHex;
    link?.peerNodeKeyHex = peerKeyHex;
    final matchedScan = _scannedByKey[peerKeyHex];
    if (matchedScan != null) {
      matchedScan.resolvedNodeId = peerId;
      matchedScan.connectFailures = 0;
      peerRssiDbm[peerId] = matchedScan.rssi;
      peerRssiSeenAt[peerId] = matchedScan.seenAt;
    } else {
      for (final sp in _scannedByKey.values) {
        if (sp.macAddress.toUpperCase() == event.macAddress.toUpperCase() ||
            sp.resolvedNodeId == peerId) {
          sp.resolvedNodeId = peerId;
          sp.connectFailures = 0;
          peerRssiDbm[peerId] = sp.rssi;
          peerRssiSeenAt[peerId] = sp.seenAt;
        }
      }
    }

    _updateTopologyFromPeer(peerId, hello.neighbors, now);
    onPeerDiscovered?.call(peerId);
    onPresenceChanged?.call();

    final state = _peerSync.putIfAbsent(peerId, _PeerSyncState.new);
    state.remoteDbHash64 = hello.dbHash64;
    if (hello.deepHash64 != 0) state.remoteDeepHash64 = hello.deepHash64;
    state.remoteVector = MeshCatchup.mergeVectors(
      state.remoteVector,
      hello.versionVector,
    );
    if (hello.windowBuckets.length == DatabaseService.fingerprintBucketCount * 4) {
      state.remoteWindowBuckets = DatabaseService.decodeBucketFingerprints(
        hello.windowBuckets,
      );
    }
    if (hello.deepBuckets != null &&
        hello.deepBuckets!.length == DatabaseService.deepBucketCount * 4) {
      state.remoteDeepBuckets = DatabaseService.decodeDeepBuckets(
        hello.deepBuckets!,
      );
    }
    state.noProgressRounds = 0;
    state.sentDeepBucketsForCurrentHash = false;

    await _reconcileWithPeer(peerId, state);
  }

  Future<void> _onLivePushFrame(
    V2FrameEvent event,
    V2ActiveLink? link,
    V2LivePushFrame push,
  ) async {
    final peerId = event.peerNodeId.isNotEmpty
        ? event.peerNodeId
        : (link?.peerNodeId ?? '');
    final now = DateTime.now();
    if (peerId.isNotEmpty) {
      directSeenAt[peerId] = now;
      networkLastSeen[peerId] = now;
      lastActivityAtByPeer[peerId] = now;
    }

    final peerState = peerId.isNotEmpty
        ? _peerSync.putIfAbsent(peerId, _PeerSyncState.new)
        : null;

    // Fast O(1) in-memory dedup before touching SQLite!
    final incomingMsgs = push.changeset['messages'];
    final filteredChangeset = Map<String, dynamic>.from(push.changeset);
    if (incomingMsgs is List && incomingMsgs.isNotEmpty) {
      final unseen = <dynamic>[];
      for (final raw in incomingMsgs) {
        if (raw is! Map) continue;
        final id = raw['msg_id']?.toString() ?? '';
        if (id.isNotEmpty) {
          peerState?.rememberMsgId(id);
          if (_recentSeenMsgIds.contains(id)) continue;
        }
        unseen.add(raw);
      }
      if (unseen.isEmpty) {
        filteredChangeset.remove('messages');
      } else {
        filteredChangeset['messages'] = unseen;
      }
    }

    final db = await getDatabase();
    MergeFastResult mergeResult = const MergeFastResult(
      newMessages: <Map<String, dynamic>>[],
      newUsers: <Map<String, dynamic>>[],
      changedAny: false,
    );

    if (filteredChangeset.isNotEmpty) {
      traceBenchmarkMessageRows(
        'MERGE_STARTED',
        filteredChangeset,
        fields: {'TARGET_MAC': event.macAddress, 'MERGE_PATH': 'v2_live_push'},
      );
      mergeResult = await db.mergeFastChangeset(filteredChangeset);
      for (final row in mergeResult.newMessages) {
        final id = row['msg_id']?.toString();
        if (id != null && id.isNotEmpty) _rememberRecentMsgId(id);
      }
      if (mergeResult.changedAny) {
        traceBenchmarkMessageRows(
          'MERGED',
          filteredChangeset,
          fields: {'TARGET_MAC': event.macAddress, 'MERGE_PATH': 'v2_live_push'},
        );
        _scheduleAdvertHashRefresh();
      }
    }

    // Advance our view of sender's vector from the rows they just pushed.
    if (peerState != null && push.changeset.isNotEmpty) {
      peerState.remoteVector = MeshCatchup.mergeVectorFromChangeset(
        peerState.remoteVector,
        push.changeset,
      );
    }

    // Instant parallel multi-hop relay BEFORE the DB hash scan so 2-hop latency has zero DB hash overhead.
    // Skip peers that are already direct neighbors of the sender (topology-aware dedup avoids
    // 33-50% redundant triangle-burst traffic while keeping 0ms relay for true multi-hop paths).
    if (mergeResult.hasNewLiveRows) {
      final relayChangeset = <String, dynamic>{
        if (mergeResult.newMessages.isNotEmpty)
          'messages': mergeResult.newMessages,
        if (mergeResult.newUsers.isNotEmpty) 'users': mergeResult.newUsers,
      };
      final relayMsgIds = [
        for (final row in mergeResult.newMessages)
          if (row['msg_id'] != null) row['msg_id'].toString(),
      ];
      final senderDirectNeighbors =
          peerId.isNotEmpty ? (meshTopology[peerId] ?? const <String>{}) : const <String>{};
      final exclude = <String>{if (peerId.isNotEmpty) peerId};
      for (final otherPeer in _linkIdByPeer.keys) {
        if (exclude.contains(otherPeer)) continue;
        // If sender is directly linked to otherPeer, sender already broadcast to them directly.
        if (senderDirectNeighbors.contains(otherPeer)) {
          exclude.add(otherPeer);
          continue;
        }
        if (relayMsgIds.isNotEmpty) {
          final otherState = _peerSync[otherPeer];
          if (otherState != null &&
              relayMsgIds.every(otherState.knownMsgIds.contains)) {
            exclude.add(otherPeer);
          }
        }
      }
      if (_linkIdByPeer.keys.any((p) => !exclude.contains(p))) {
        final relayBatchId = _nextBatchId++;
        final relayFrame = MeshV2Codec.encodeLivePush(
          batchId: relayBatchId,
          changeset: relayChangeset,
        );
        await _broadcastLiveFrame(
          relayFrame,
          relayBatchId,
          relayMsgIds,
          excludePeerIds: exclude,
        );
      }
    }

    // ACK sender (14 bytes, non-blocking). Rate-limit full DB hash recomputes during heavy
    // bursts (sending 0 = hash deferred) while keeping interactive messages exact immediately.
    final nowAck = DateTime.now();
    var localHash = 0;
    if (nowAck.difference(_lastLiveAckHashAt) >= liveAckHashThrottle) {
      _lastLiveAckHashAt = nowAck;
      localHash = await db.getDatabaseHash();
    }
    final ackFrame = MeshV2Codec.encodeLiveAck(
      batchId: push.batchId,
      dbHash64: localHash,
    );
    await transport.sendFrame(
      linkId: event.linkId,
      peerNodeId: peerId.isEmpty ? null : peerId,
      payload: ackFrame,
      highPriority: true,
    );
  }

  Future<void> _onLiveAckFrame(
    V2FrameEvent event,
    V2ActiveLink? link,
    V2LiveAckFrame ack,
  ) async {
    final peerId = event.peerNodeId.isNotEmpty
        ? event.peerNodeId
        : (link?.peerNodeId ?? '');
    if (peerId.isEmpty) return;

    final state = _peerSync.putIfAbsent(peerId, _PeerSyncState.new);
    final relayedIds = state.pendingLiveBatches.remove(ack.batchId);
    if (relayedIds != null && relayedIds.isNotEmpty) {
      onMessagesRelayed?.call(peerId, relayedIds);
    }
    if (ack.dbHash64 != 0) {
      state.remoteDbHash64 = ack.dbHash64;
      final db = await getDatabase();
      final localHash = await db.getDatabaseHash();
      _recordObservedHash(peerId, ack.dbHash64, localHash: localHash);
      onPresenceChanged?.call();
    }
  }

  Future<void> _onSyncStateFrame(
    V2FrameEvent event,
    V2ActiveLink? link,
    V2SyncStateFrame syncState,
  ) async {
    final peerId = event.peerNodeId.isNotEmpty
        ? event.peerNodeId
        : (link?.peerNodeId ?? '');
    if (peerId.isEmpty) return;

    final state = _peerSync.putIfAbsent(peerId, _PeerSyncState.new);
    state.remoteDbHash64 = syncState.dbHash64;
    if (syncState.deepHash64 != 0) {
      state.remoteDeepHash64 = syncState.deepHash64;
    }
    state.remoteVector = MeshCatchup.mergeVectors(
      state.remoteVector,
      syncState.versionVector,
    );
    if (syncState.windowBuckets.length ==
        DatabaseService.fingerprintBucketCount * 4) {
      state.remoteWindowBuckets = DatabaseService.decodeBucketFingerprints(
        syncState.windowBuckets,
      );
    }
    if (syncState.deepBuckets != null &&
        syncState.deepBuckets!.length == DatabaseService.deepBucketCount * 4) {
      state.remoteDeepBuckets = DatabaseService.decodeDeepBuckets(
        syncState.deepBuckets!,
      );
    }
    state.noProgressRounds = 0;

    await _reconcileWithPeer(peerId, state);
  }

  Future<void> _onBulkBatchFrame(
    V2FrameEvent event,
    V2ActiveLink? link,
    V2BulkBatchFrame batch,
  ) async {
    final peerId = event.peerNodeId.isNotEmpty
        ? event.peerNodeId
        : (link?.peerNodeId ?? '');
    final now = DateTime.now();
    if (peerId.isNotEmpty) {
      directSeenAt[peerId] = now;
      networkLastSeen[peerId] = now;
      lastActivityAtByPeer[peerId] = now;
    }

    final db = await getDatabase();
    traceBenchmarkMessageRows(
      'MERGE_STARTED',
      batch.changeset,
      fields: {'TARGET_MAC': event.macAddress, 'MERGE_PATH': 'v2_bulk_batch'},
    );
    final merged = await db.mergeFastChangeset(batch.changeset);
    if (merged.changedAny) {
      for (final row in merged.newMessages) {
        final id = row['msg_id']?.toString();
        if (id != null && id.isNotEmpty) _rememberRecentMsgId(id);
      }
      traceBenchmarkMessageRows(
        'MERGED',
        batch.changeset,
        fields: {'TARGET_MAC': event.macAddress, 'MERGE_PATH': 'v2_bulk_batch'},
      );
      _scheduleAdvertHashRefresh();
    }

    final localHash = await db.getDatabaseHash();
    final vector = await db.getVersionVector();
    final windowBuckets = await db.getBucketFingerprintBlob();
    final deep = db.freshDeepDigest;

    // Immediately ACK with updated vector & window fingerprints so sender streams next page with zero pause!
    final ackFrame = MeshV2Codec.encodeBulkAck(
      batchId: batch.batchId,
      dbHash64: localHash,
      deepHash64: deep?.hash ?? 0,
      versionVector: vector,
      windowBuckets: windowBuckets,
    );
    await transport.sendFrame(
      linkId: event.linkId,
      peerNodeId: peerId.isEmpty ? null : peerId,
      payload: ackFrame,
      highPriority: false,
    );

    // If this bulk batch brought new history and we have other connected peers whose hash differs,
    // immediately notify them via SYNC_STATE so multi-hop catch-up cascades cleanly!
    if (merged.changedAny) {
      for (final otherPeer in List<String>.of(_linkIdByPeer.keys)) {
        if (otherPeer == peerId) continue;
        final otherState = _peerSync[otherPeer];
        if (otherState == null || otherState.remoteDbHash64 != localHash) {
          unawaited(_sendSyncStateToPeer(otherPeer, includeDeepBuckets: false));
        }
      }
    }
  }

  Future<void> _onBulkAckFrame(
    V2FrameEvent event,
    V2ActiveLink? link,
    V2BulkAckFrame ack,
  ) async {
    final peerId = event.peerNodeId.isNotEmpty
        ? event.peerNodeId
        : (link?.peerNodeId ?? '');
    if (peerId.isEmpty) return;

    final state = _peerSync.putIfAbsent(peerId, _PeerSyncState.new);
    state.remoteDbHash64 = ack.dbHash64;
    if (ack.deepHash64 != 0) state.remoteDeepHash64 = ack.deepHash64;
    state.remoteVector = MeshCatchup.mergeVectors(
      state.remoteVector,
      ack.versionVector,
    );
    if (ack.windowBuckets.length == DatabaseService.fingerprintBucketCount * 4) {
      state.remoteWindowBuckets = DatabaseService.decodeBucketFingerprints(
        ack.windowBuckets,
      );
    }
    if (state.activeBulkBatchId == ack.batchId) {
      state.bulkInFlight = false;
      state.activeBulkBatchId = null;
      state.activeBulkSentAt = null;
    }

    await _reconcileWithPeer(peerId, state);
  }

  Future<void> _onGossipFrame(
    V2FrameEvent event,
    V2ActiveLink? link,
    V2GossipFrame gossip,
  ) async {
    final peerId = event.peerNodeId.isNotEmpty
        ? event.peerNodeId
        : (link?.peerNodeId ?? '');
    if (peerId.isEmpty) return;

    final now = DateTime.now();
    directSeenAt[peerId] = now;
    networkLastSeen[peerId] = now;
    _updateTopologyFromPeer(peerId, gossip.neighbors, now);

    final db = await getDatabase();
    final localHash = await db.getDatabaseHash();
    for (final entry in gossip.peerHashes.entries) {
      if (entry.key == _localNodeId) continue;
      _recordObservedHash(
        entry.key,
        entry.value.hash,
        localHash: localHash,
        observedAtMs: entry.value.observedAtMs,
      );
    }
    _recordObservedHash(peerId, gossip.dbHash64, localHash: localHash);
    onPresenceChanged?.call();

    final state = _peerSync.putIfAbsent(peerId, _PeerSyncState.new);
    final oldDbHash = state.remoteDbHash64;
    final oldDeepHash = state.remoteDeepHash64;
    state.remoteDbHash64 = gossip.dbHash64;
    if (gossip.deepHash64 != 0) state.remoteDeepHash64 = gossip.deepHash64;

    final localDeepHash = db.freshDeepDigest?.hash;
    final dbDiffers = gossip.dbHash64 != localHash;
    final deepDiffers =
        localDeepHash != null &&
        gossip.deepHash64 != 0 &&
        gossip.deepHash64 != localDeepHash;
    if ((dbDiffers && oldDbHash != gossip.dbHash64) ||
        (deepDiffers && oldDeepHash != gossip.deepHash64)) {
      await _sendSyncStateToPeer(peerId, includeDeepBuckets: deepDiffers);
    }
  }

  Future<void> _reconcileWithPeer(String peerId, _PeerSyncState state) async {
    if (!_running || !_linkIdByPeer.containsKey(peerId)) return;
    final db = await getDatabase();
    final localHash = await db.getDatabaseHash();
    final localDeep = db.freshDeepDigest;

    if (state.remoteDbHash64 != null) {
      _recordObservedHash(peerId, state.remoteDbHash64!, localHash: localHash);
      onPresenceChanged?.call();
    }

    final windowMatches = state.remoteDbHash64 == localHash;
    final deepDiffers =
        localDeep != null &&
        state.remoteDeepHash64 != null &&
        state.remoteDeepHash64 != 0 &&
        state.remoteDeepHash64 != localDeep.hash;

    if (windowMatches && !deepDiffers) {
      peerCaughtUp[peerId] = true;
      state.noProgressRounds = 0;
      return;
    }

    // If deep hashes differ and we haven't shared our deep buckets yet, send them now.
    if (deepDiffers &&
        state.remoteDeepBuckets == null &&
        !state.sentDeepBucketsForCurrentHash) {
      state.sentDeepBucketsForCurrentHash = true;
      await _sendSyncStateToPeer(peerId, includeDeepBuckets: true);
    }

    // Guard against stuck bulk ACK (e.g. dropped frame).
    if (state.bulkInFlight) {
      final sentAt = state.activeBulkSentAt;
      if (sentAt != null && DateTime.now().difference(sentAt).inSeconds < 4) {
        state.bulkPending = true;
        return;
      }
      state.bulkInFlight = false;
    }

    await _pumpNextBulkBatch(peerId, state, db, localHash, localDeep);
  }

  Future<void> _pumpNextBulkBatch(
    String peerId,
    _PeerSyncState state,
    DatabaseService db,
    int localHash,
    DeepDigest? localDeep,
  ) async {
    if (!_running || !_linkIdByPeer.containsKey(peerId)) return;

    Map<String, dynamic> selected = <String, dynamic>{};
    var isRepair = false;

    // 1. Version-vector delta (fastest for forward catch-up after offline period).
    if (state.remoteVector.isNotEmpty) {
      final delta = await db.getDeltaChangeset(
        state.remoteVector,
        maxRows: bulkPageRows,
      );
      if (delta.isNotEmpty) {
        selected = MeshCatchup.takeOldest(delta, maxRows: bulkPageRows);
      }
    }

    // 2. Recent-window XOR bucket mismatch (heals scattered gaps below vector frontier).
    if (selected.isEmpty &&
        state.remoteDbHash64 != localHash &&
        state.remoteWindowBuckets != null) {
      selected = await db.getRowsForMismatchedBuckets(
        state.remoteWindowBuckets!,
        maxRows: bulkPageRows,
        peerKey: peerId,
      );
      isRepair = selected.isNotEmpty;
    }

    // 3. Whole-history deep bucket mismatch (heals gaps older than 1,024-row window).
    if (selected.isEmpty &&
        localDeep != null &&
        state.remoteDeepHash64 != null &&
        state.remoteDeepHash64 != 0 &&
        state.remoteDeepHash64 != localDeep.hash &&
        state.remoteDeepBuckets != null) {
      selected = await db.getRowsForDeepMismatch(
        state.remoteDeepBuckets!,
        maxRows: bulkPageRows,
        peerKey: peerId,
      );
      isRepair = selected.isNotEmpty;
    }

    if (selected.isEmpty) {
      // We have nothing to push to peer; peer may have rows we lack.
      // Send our fresh state if hashes still differ so the peer pushes to us!
      if (state.remoteDbHash64 != localHash) {
        final sig = localHash ^ (state.remoteDbHash64 ?? 0);
        if (state.lastNoProgressSignature != sig) {
          state.lastNoProgressSignature = sig;
          state.noProgressRounds = 1;
          await _sendSyncStateToPeer(
            peerId,
            includeDeepBuckets:
                localDeep != null &&
                state.remoteDeepHash64 != null &&
                state.remoteDeepHash64 != 0 &&
                state.remoteDeepHash64 != localDeep.hash,
          );
        }
      }
      return;
    }

    // Fit batch inside the 48 KiB compressed frame cap by halving if needed.
    var rows = selected;
    final batchId = _nextBatchId++;
    var encoded = MeshV2Codec.encodeBulkBatch(
      batchId: batchId,
      isRepair: isRepair,
      hasMore: MeshCatchup.rowCount(rows) >= bulkPageRows,
      changeset: rows,
    );
    while (encoded.length > maxCompressedBulkBytes) {
      var shrunk = false;
      final next = <String, dynamic>{};
      for (final entry in rows.entries) {
        final list = entry.value as List;
        if (list.length > 1) {
          shrunk = true;
          next[entry.key] = list.sublist(0, (list.length + 1) ~/ 2);
        } else {
          next[entry.key] = list;
        }
      }
      if (!shrunk) break;
      rows = next;
      encoded = MeshV2Codec.encodeBulkBatch(
        batchId: batchId,
        isRepair: isRepair,
        hasMore: true,
        changeset: rows,
      );
    }

    state.bulkInFlight = true;
    state.bulkPending = false;
    state.activeBulkBatchId = batchId;
    state.activeBulkSentAt = DateTime.now();

    final ok = await transport.sendFrame(
      peerNodeId: peerId,
      payload: encoded,
      highPriority: false,
    );
    if (!ok) {
      state.bulkInFlight = false;
      state.activeBulkBatchId = null;
      return;
    }
    lastActivityAtByPeer[peerId] = DateTime.now();
    if (!isRepair) {
      state.remoteVector = MeshCatchup.mergeVectorFromChangeset(
        state.remoteVector,
        rows,
      );
    }
    final sentMsgIds = benchmarkMessageIds(rows);
    if (sentMsgIds.isNotEmpty) {
      onMessagesRelayed?.call(peerId, sentMsgIds);
    }
  }

  Future<void> _sendSyncStateToPeer(
    String peerId, {
    required bool includeDeepBuckets,
  }) async {
    if (!_running || !_linkIdByPeer.containsKey(peerId)) return;
    final db = await getDatabase();
    final dbHash = await db.getDatabaseHash();
    final vector = await db.getVersionVector();
    final windowBuckets = await db.getBucketFingerprintBlob();
    final deep = includeDeepBuckets
        ? (await db.computeDeepDigest())
        : db.freshDeepDigest;
    final frame = MeshV2Codec.encodeSyncState(
      dbHash64: dbHash,
      deepHash64: deep?.hash ?? 0,
      versionVector: vector,
      windowBuckets: windowBuckets,
      deepBuckets: includeDeepBuckets ? deep?.buckets : null,
    );
    await transport.sendFrame(
      peerNodeId: peerId,
      payload: frame,
      highPriority: false,
    );
  }

  void _onDeepDigestReady() {
    if (!_running) return;
    unawaited(() async {
      final db = await getDatabase();
      final deep = db.freshDeepDigest;
      if (deep == null) return;
      for (final peerId in List<String>.of(_linkIdByPeer.keys)) {
        final state = _peerSync[peerId];
        if (state == null) continue;
        if (state.remoteDeepHash64 == null ||
            state.remoteDeepHash64 == 0 ||
            state.remoteDeepHash64 != deep.hash) {
          state.sentDeepBucketsForCurrentHash = false;
          await _sendSyncStateToPeer(
            peerId,
            includeDeepBuckets:
                state.remoteDeepHash64 != null &&
                state.remoteDeepHash64 != 0 &&
                state.remoteDeepHash64 != deep.hash,
          );
        }
      }
    }());
  }

  Future<void> _runAntiEntropyTick() async {
    if (!_running) return;
    final db = await getDatabase();
    final localHash = await db.getDatabaseHash();
    final localDeepHash = db.freshDeepDigest?.hash ?? 0;

    // 1. Send compact gossip to all connected peers & trigger catch-up on any hash drift.
    final gossipFrame = MeshV2Codec.encodeGossip(
      dbHash64: localHash,
      deepHash64: localDeepHash,
      neighbors: currentDirectNeighborIds,
      peerHashes: Map<String, ({int hash, int observedAtMs})>.from(
        peerObservedHash,
      ),
    );
    for (final peerId in List<String>.of(_linkIdByPeer.keys)) {
      await transport.sendFrame(
        peerNodeId: peerId,
        payload: gossipFrame,
        highPriority: false,
      );
      final state = _peerSync[peerId];
      if (state != null &&
          !state.bulkInFlight &&
          ((state.remoteDbHash64 != null && state.remoteDbHash64 != localHash) ||
              (localDeepHash != 0 &&
                  state.remoteDeepHash64 != null &&
                  state.remoteDeepHash64 != 0 &&
                  state.remoteDeepHash64 != localDeepHash))) {
        await _reconcileWithPeer(peerId, state);
      }
    }

    // 2. Retry connecting to any recently scanned peer without an active link.
    final now = DateTime.now();
    for (final sp in List<_ScannedPeer>.of(_scannedByKey.values)) {
      if (now.difference(sp.seenAt).inSeconds > 15) continue;
      final adv = MeshV2Advert(
        macAddress: sp.macAddress,
        rssi: sp.rssi,
        seenAt: sp.seenAt,
        advertisesService: true,
        primaryTagHex: sp.nodeKeyHex.substring(0, 8),
        nodeKeyHex: sp.nodeKeyHex,
        dbHash64: sp.dbHash64,
        l2capPsm: sp.l2capPsm,
        caps: sp.caps,
      );
      _maybeConnectScannedPeer(sp, adv, now);
    }
  }

  void _scheduleAdvertHashRefresh() {
    _advertHashTimer?.cancel();
    _advertHashTimer = Timer(advertHashDebounceDelay, () {
      _advertHashTimer = null;
      if (!_running) return;
      unawaited(() async {
        final db = await getDatabase();
        final h = await db.getDatabaseHash();
        if (h == _lastAdvertisedHash64) return;
        _lastAdvertisedHash64 = h;
        final bytes = await db.getDatabaseHashBytes();
        await transport.updateAdvertiserHash(bytes);
      }());
    });
  }

  void _markAllPeersBehind() {
    for (final peerId in {..._linkIdByPeer.keys, ...peerCaughtUp.keys}) {
      peerCaughtUp[peerId] = false;
    }
    onPresenceChanged?.call();
  }

  void _rememberRecentMsgId(String id) {
    _recentSeenMsgIds.remove(id);
    _recentSeenMsgIds.add(id);
    while (_recentSeenMsgIds.length > _maxRecentSeenMsgIds) {
      _recentSeenMsgIds.remove(_recentSeenMsgIds.first);
    }
  }

  void _recordObservedHash(
    String peerId,
    int remoteHash, {
    int? localHash,
    int? observedAtMs,
  }) {
    final at = observedAtMs ?? DateTime.now().millisecondsSinceEpoch;
    final prev = peerObservedHash[peerId];
    if (prev != null && at < prev.observedAtMs) return;
    peerObservedHash[peerId] = (hash: remoteHash, observedAtMs: at);
    if (localHash != null) {
      peerCaughtUp[peerId] = remoteHash == localHash;
    }
  }

  void _updateTopologyFromPeer(
    String peerId,
    List<String> neighbors,
    DateTime now,
  ) {
    final set = <String>{};
    for (final n in neighbors) {
      if (n.isEmpty || n == _localNodeId) continue;
      set.add(n);
      networkLastSeen[n] = now;
    }
    meshTopology[peerId] = set;
  }

  static Future<String> _computeNodeKeyHex(String nodeId) async {
    final hash = await Sha256().hash(utf8.encode(nodeId));
    final sb = StringBuffer();
    for (var i = 0; i < 8 && i < hash.bytes.length; i++) {
      sb.write((hash.bytes[i] & 0xFF).toRadixString(16).padLeft(2, '0'));
    }
    return sb.toString();
  }
}
