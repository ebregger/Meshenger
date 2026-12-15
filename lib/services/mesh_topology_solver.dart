import 'dart:collection';

/// Canonical undirected edge between two nodes identified by lowercase 16-hex `nodeKeyHex`.
class MeshEdge implements Comparable<MeshEdge> {
  MeshEdge(String u, String v)
    : a = u.compareTo(v) <= 0 ? u : v,
      b = u.compareTo(v) <= 0 ? v : u {
    if (u == v) {
      throw ArgumentError('Self-loop edge not allowed: $u');
    }
  }

  final String a;
  final String b;

  bool contains(String key) => a == key || b == key;

  String other(String key) {
    if (a == key) return b;
    if (b == key) return a;
    throw ArgumentError('Key $key not in edge $this');
  }

  @override
  int compareTo(MeshEdge other) {
    final cmpA = a.compareTo(other.a);
    return cmpA != 0 ? cmpA : b.compareTo(other.b);
  }

  @override
  bool operator ==(Object other) =>
      other is MeshEdge && a == other.a && b == other.b;

  @override
  int get hashCode => Object.hash(a, b);

  @override
  String toString() => '$a<->$b';
}

/// A BLE-visible peer candidate advertised in a node's Link-State Advertisement (LSA).
class MeshLsaCandidate {
  const MeshLsaCandidate({
    required this.nodeKeyHex,
    required this.signalTier,
  });

  /// 16-hex-char SHA-256 nodeKey of the visible peer.
  final String nodeKeyHex;

  /// Coarse sticky RSSI quality tier: 3 = strong, 2 = medium, 1 = weak.
  final int signalTier;

  @override
  bool operator ==(Object other) =>
      other is MeshLsaCandidate &&
      nodeKeyHex == other.nodeKeyHex &&
      signalTier == other.signalTier;

  @override
  int get hashCode => Object.hash(nodeKeyHex, signalTier);
}

/// Link-State Advertisement published by a single node and flooded across the mesh.
///
/// Contains enough compact state for every node to independently reconstruct the exact
/// same visibility graph `G_vis`, active link graph `G_act`, and per-node hardware
/// link capacity so the leaderless topology solver converges deterministically.
class MeshLsaRecord {
  const MeshLsaRecord({
    required this.nodeKeyHex,
    required this.nodeId,
    required this.seq,
    required this.maxLinks,
    required this.flags,
    required this.activeKeys,
    required this.visibleCandidates,
  });

  static const int flag2mPhy = 1 << 0;
  static const int flagModernBle = 1 << 1;
  static const int flagConstrained = 1 << 2;

  final String nodeKeyHex;
  final String nodeId;
  final int seq;
  final int maxLinks;
  final int flags;
  final List<String> activeKeys;
  final List<MeshLsaCandidate> visibleCandidates;

  bool get supports2mPhy => (flags & flag2mPhy) != 0;
  bool get supportsModernBle => (flags & flagModernBle) != 0;
  bool get isConstrained => (flags & flagConstrained) != 0;
}

/// Shortest-path multi-hop route to an indirectly connected peer.
class MeshIndirectRoute {
  const MeshIndirectRoute({
    required this.nodeKeyHex,
    required this.nodeId,
    required this.hops,
    required this.nextHopKeyHex,
    required this.nextHopNodeId,
  });

  final String nodeKeyHex;
  final String? nodeId;
  final int hops;
  final String nextHopKeyHex;
  final String? nextHopNodeId;
}

/// Deterministic overlay solution computed identically on every node from converged LSAs.
class MeshTopologyPlan {
  const MeshTopologyPlan({
    required this.allNodes,
    required this.targetEdges,
    required this.activeEdges,
    required this.visibleEdges,
    required this.desiredNeighbors,
    required this.connectedNeighbors,
    required this.connectablePeers,
    required this.indirectRoutes,
    required this.edgesToAdd,
    required this.edgesToDrop,
    required this.isTargetConnected,
    required this.targetDiameter,
  });

  /// All known nodeKeyHex vertices in the visibility graph.
  final Set<String> allNodes;

  /// Canonical target overlay edges (bounded per-node capacity, low diameter, 2-connected).
  final Set<MeshEdge> targetEdges;

  /// Currently active BLE link edges across the mesh (from LSAs).
  final Set<MeshEdge> activeEdges;

  /// All BLE-visible candidate edges across the mesh (from LSAs).
  final Set<MeshEdge> visibleEdges;

  /// Target direct neighbors for `localNodeKeyHex` in [targetEdges].
  final Set<String> desiredNeighbors;

  /// Currently connected direct neighbors for `localNodeKeyHex` in [activeEdges].
  final Set<String> connectedNeighbors;

  /// BLE-visible peers `localNodeKeyHex` could directly connect to (with signal tier).
  final Map<String, int> connectablePeers;

  /// Multi-hop indirect peers reachable via [activeEdges] (`hops >= 2`).
  final Map<String, MeshIndirectRoute> indirectRoutes;

  /// Desired neighbors not yet connected (`desiredNeighbors \ connectedNeighbors`).
  final Set<String> edgesToAdd;

  /// Active neighbors outside the new target overlay (`connectedNeighbors \ desiredNeighbors`).
  final Set<String> edgesToDrop;

  /// True iff [targetEdges] connects every component that is connected in [visibleEdges].
  final bool isTargetConnected;

  /// Longest shortest-path hop count in the largest component of [targetEdges].
  final int targetDiameter;
}

class _WeightedCandidate {
  _WeightedCandidate({
    required this.edge,
    required this.tier,
    required this.fastCount,
    required this.minCapacity,
    required this.pairHash,
  });

  final MeshEdge edge;
  final int tier;
  final int fastCount;
  final int minCapacity;
  final int pairHash;
}

/// Pure, leaderless, deterministic mesh topology solver.
///
/// Given any converged map of [MeshLsaRecord]s, every node independently computes the
/// bit-for-bit identical target overlay graph:
/// - **Phase 1 (Capacity-Aware Max-Quality Spanning Forest):** Kruskal MST prioritizing
///   stronger sticky signal tiers, 2M PHY transit links, and higher-capacity nodes while
///   respecting each device's advertised `maxLinks` capacity (supporting constrained legacy
///   hardware alongside modern phones without overloading older BLE controllers).
/// - **Phase 2 (Diameter-Minimizing Redundancy Chords):** Greedily adds edges connecting
///   the farthest-apart nodes in the current overlay first (collapsing hop count / diameter
///   and lifting degree-1 leaves to 2-connected cycles so any single node departure never
///   partitions the mesh).
class MeshTopologySolver {
  static const int defaultMaxLinks = 4;
  static const int emergencyHardCap = 6;
  static const int maxLsaVisibleCandidates = 16;

  /// Coarse sticky RSSI quantization with 5–6 dBm hysteresis so RF noise never causes
  /// topology flapping:
  /// - Tier 3 (Strong): `>= -65 dBm` (drops to 2 below `-71 dBm`)
  /// - Tier 2 (Medium): `-80..-66 dBm` (drops to 1 below `-86 dBm`, rises to 3 at `>= -65 dBm`)
  /// - Tier 1 (Weak): `< -80 dBm` (rises to 2 at `>= -75 dBm`)
  static int quantizeRssiWithHysteresis(int rssiDbm, int? previousTier) {
    if (previousTier == 3) {
      if (rssiDbm >= -71) return 3;
      return rssiDbm >= -86 ? 2 : 1;
    }
    if (previousTier == 2) {
      if (rssiDbm >= -65) return 3;
      if (rssiDbm >= -86) return 2;
      return 1;
    }
    if (previousTier == 1) {
      if (rssiDbm >= -65) return 3;
      if (rssiDbm >= -75) return 2;
      return 1;
    }
    if (rssiDbm >= -65) return 3;
    if (rssiDbm >= -80) return 2;
    return 1;
  }

  /// Symmetric 32-bit FNV-1a hash of an unordered key pair (identical to Kotlin
  /// `MeshV2Policy.pairHash32`). Returns unsigned 32-bit int `[0..0xFFFFFFFF]`.
  static int pairHash32(String keyA, String keyB) {
    final first = keyA.compareTo(keyB) <= 0 ? keyA : keyB;
    final second = keyA.compareTo(keyB) <= 0 ? keyB : keyA;
    var h = 0x811c9dc5;
    for (var i = 0; i < first.length; i++) {
      h ^= first.codeUnitAt(i) & 0xFF;
      h = (h * 0x01000193) & 0xFFFFFFFF;
    }
    h ^= 0x3A; // ':'
    h = (h * 0x01000193) & 0xFFFFFFFF;
    for (var i = 0; i < second.length; i++) {
      h ^= second.codeUnitAt(i) & 0xFF;
      h = (h * 0x01000193) & 0xFFFFFFFF;
    }
    return h;
  }

  /// Computes the canonical deterministic overlay plan from [lsas].
  static MeshTopologyPlan solve({
    required String localNodeKeyHex,
    required Map<String, MeshLsaRecord> lsas,
    Map<String, String> knownNodeIdsByKey = const <String, String>{},
    int defaultCapacity = defaultMaxLinks,
    int hardCapacityCap = emergencyHardCap,
  }) {
    final vertices = <String>{if (localNodeKeyHex.isNotEmpty) localNodeKeyHex};
    final capByNode = <String, int>{};
    final fastByNode = <String, bool>{};
    final nodeIdByKey = <String, String>{...knownNodeIdsByKey};

    final activeEdges = <MeshEdge>{};
    final visibleTierByEdge = <MeshEdge, int>{};
    final localConnectable = <String, int>{};

    // Index each LSA's claimed active & visible neighbor sets so we can:
    // 1. Confirm active edges bilaterally when both endpoints have LSAs (so a dead node's
    //    stale LSA never keeps ghost active edges alive after its neighbors disconnect).
    // 2. Exclude departed nodes whose stale LSA is no longer referenced by any live neighbor.
    final activeClaimsByOrigin = <String, Set<String>>{};
    final visibleClaimsByOrigin = <String, Map<String, int>>{};
    final referencedByOther = <String>{};

    for (final lsa in lsas.values) {
      final u = lsa.nodeKeyHex;
      if (u.isEmpty) continue;
      if (lsa.nodeId.isNotEmpty) {
        nodeIdByKey[u] = lsa.nodeId;
      }
      final act = <String>{};
      for (final v in lsa.activeKeys) {
        if (v.isEmpty || v == u) continue;
        act.add(v);
        referencedByOther.add(v);
      }
      activeClaimsByOrigin[u] = act;

      final vis = <String, int>{};
      for (final cand in lsa.visibleCandidates) {
        final v = cand.nodeKeyHex;
        if (v.isEmpty || v == u) continue;
        final tier = cand.signalTier.clamp(1, 3);
        final prev = vis[v] ?? 0;
        if (tier > prev) vis[v] = tier;
        referencedByOther.add(v);
      }
      visibleClaimsByOrigin[u] = vis;
    }

    // A remote LSA node is considered departed if at least one other LSA exists and
    // zero other nodes still report it as active or visible.
    final departedKeys = <String>{};
    if (lsas.length > 1) {
      for (final u in lsas.keys) {
        if (u == localNodeKeyHex) continue;
        if (!referencedByOther.contains(u)) {
          departedKeys.add(u);
        }
      }
    }

    for (final lsa in lsas.values) {
      final u = lsa.nodeKeyHex;
      if (u.isEmpty || departedKeys.contains(u)) continue;
      vertices.add(u);
      capByNode[u] = lsa.maxLinks.clamp(1, hardCapacityCap);
      fastByNode[u] = lsa.supports2mPhy;

      for (final v in activeClaimsByOrigin[u] ?? const <String>{}) {
        if (departedKeys.contains(v)) continue;
        // If endpoint v also has a live LSA, require v to still claim u as active;
        // otherwise a crashed node's stale LSA could ghost-keep a dead link.
        final peerClaims = activeClaimsByOrigin[v];
        if (peerClaims != null && !peerClaims.contains(u)) continue;
        vertices.add(v);
        final edge = MeshEdge(u, v);
        activeEdges.add(edge);
        final prev = visibleTierByEdge[edge] ?? 0;
        if (2 > prev) visibleTierByEdge[edge] = 2;
      }

      for (final entry in (visibleClaimsByOrigin[u] ?? const <String, int>{}).entries) {
        final v = entry.key;
        if (departedKeys.contains(v)) continue;
        vertices.add(v);
        final tier = entry.value;
        final edge = MeshEdge(u, v);
        final prev = visibleTierByEdge[edge] ?? 0;
        if (tier > prev) visibleTierByEdge[edge] = tier;
        if (u == localNodeKeyHex) {
          final prevLocal = localConnectable[v] ?? 0;
          if (tier > prevLocal) localConnectable[v] = tier;
        }
      }
    }

    // Also include active neighbors in localConnectable if they were connected via inbound
    // before a scan entry arrived, and include peers whose LSA lists us as visible.
    for (final edge in visibleTierByEdge.keys) {
      if (localNodeKeyHex.isNotEmpty && edge.contains(localNodeKeyHex)) {
        final peer = edge.other(localNodeKeyHex);
        final tier = visibleTierByEdge[edge]!;
        final prevLocal = localConnectable[peer] ?? 0;
        if (tier > prevLocal) localConnectable[peer] = tier;
      }
    }

    int capOf(String u) =>
        (capByNode[u] ?? defaultCapacity).clamp(1, hardCapacityCap);
    bool fastOf(String u) => fastByNode[u] ?? true;

    // Build canonical sorted list of all candidate edges in G_vis.
    final candidates = <_WeightedCandidate>[
      for (final entry in visibleTierByEdge.entries)
        _WeightedCandidate(
          edge: entry.key,
          tier: entry.value,
          fastCount: (fastOf(entry.key.a) ? 1 : 0) + (fastOf(entry.key.b) ? 1 : 0),
          minCapacity: capOf(entry.key.a) < capOf(entry.key.b)
              ? capOf(entry.key.a)
              : capOf(entry.key.b),
          pairHash: pairHash32(entry.key.a, entry.key.b),
        ),
    ]..sort(_compareBackboneCandidates);

    final targetEdges = <MeshEdge>{};
    final degree = <String, int>{for (final v in vertices) v: 0};
    final targetAdj = <String, List<String>>{
      for (final v in vertices) v: <String>[],
    };

    void addTargetEdge(MeshEdge e) {
      if (!targetEdges.add(e)) return;
      degree[e.a] = (degree[e.a] ?? 0) + 1;
      degree[e.b] = (degree[e.b] ?? 0) + 1;
      targetAdj[e.a]!.add(e.b);
      targetAdj[e.b]!.add(e.a);
    }

    // --- Phase 1: Capacity-Aware Maximum-Quality Spanning Forest (Kruskal) ---
    final uf = _UnionFind(vertices);
    // Pass 1a: connect components strictly within each node's advertised capacity.
    for (final c in candidates) {
      final a = c.edge.a;
      final b = c.edge.b;
      if (uf.connected(a, b)) continue;
      if (degree[a]! < capOf(a) && degree[b]! < capOf(b)) {
        uf.union(a, b);
        addTargetEdge(c.edge);
      }
    }
    // Pass 1b: emergency bridge rescue up to hardCapacityCap so an isolated leaf is
    // never stranded just because its only neighbor is at soft capacity.
    for (final c in candidates) {
      final a = c.edge.a;
      final b = c.edge.b;
      if (uf.connected(a, b)) continue;
      if (degree[a]! < hardCapacityCap && degree[b]! < hardCapacityCap) {
        uf.union(a, b);
        addTargetEdge(c.edge);
      }
    }
    // Pass 1c: unconditional bridge rescue for extreme star topologies (> hardCap leaves).
    for (final c in candidates) {
      if (uf.connected(c.edge.a, c.edge.b)) continue;
      uf.union(c.edge.a, c.edge.b);
      addTargetEdge(c.edge);
    }

    // --- Phase 2: Diameter-Minimizing & 2-Connectivity Chord Augmentation ---
    // Repeatedly pick the candidate edge (a, b) with spare capacity on BOTH endpoints that:
    //  1. connects the farthest-apart pair in the current target graph (collapses diameter!),
    //  2. lifts the lowest-degree endpoint first (eliminates single-point-of-failure leaves!),
    //  3. prefers stronger signal tier and 2M PHY links,
    //  4. breaks ties strictly by (pairHash, a, b).
    final sortedVertices = vertices.toList(growable: false)..sort();
    while (true) {
      final eligible = <_WeightedCandidate>[
        for (final c in candidates)
          if (!targetEdges.contains(c.edge) &&
              degree[c.edge.a]! < capOf(c.edge.a) &&
              degree[c.edge.b]! < capOf(c.edge.b))
            c,
      ];
      if (eligible.isEmpty) break;

      final distMatrix = _allPairsHopDistances(sortedVertices, targetAdj);
      _WeightedCandidate? best;
      var bestDist = -1;
      var bestMinDeg = 1 << 30;

      for (final c in eligible) {
        final d = distMatrix[c.edge.a]?[c.edge.b] ?? (1 << 20);
        final minDeg = degree[c.edge.a]! < degree[c.edge.b]!
            ? degree[c.edge.a]!
            : degree[c.edge.b]!;

        if (best == null ||
            d > bestDist ||
            (d == bestDist && minDeg < bestMinDeg) ||
            (d == bestDist &&
                minDeg == bestMinDeg &&
                _compareBackboneCandidates(c, best) < 0)) {
          best = c;
          bestDist = d;
          bestMinDeg = minDeg;
        }
      }
      if (best == null) break;
      addTargetEdge(best.edge);
    }

    // Verify connectivity parity with G_vis and compute target diameter.
    final visUf = _UnionFind(vertices);
    for (final e in visibleTierByEdge.keys) {
      visUf.union(e.a, e.b);
    }
    var isTargetConnected = true;
    for (final e in visibleTierByEdge.keys) {
      if (!uf.connected(e.a, e.b)) {
        isTargetConnected = false;
        break;
      }
    }
    final finalDists = _allPairsHopDistances(sortedVertices, targetAdj);
    var targetDiameter = 0;
    for (final row in finalDists.values) {
      for (final d in row.values) {
        if (d > targetDiameter) targetDiameter = d;
      }
    }

    // Build local perspective (connected, connectable, desired, indirect routes).
    final desiredNeighbors = <String>{};
    final connectedNeighbors = <String>{};
    if (localNodeKeyHex.isNotEmpty) {
      for (final e in targetEdges) {
        if (e.contains(localNodeKeyHex)) {
          desiredNeighbors.add(e.other(localNodeKeyHex));
        }
      }
      for (final e in activeEdges) {
        if (e.contains(localNodeKeyHex)) {
          connectedNeighbors.add(e.other(localNodeKeyHex));
        }
      }
    }

    final indirectRoutes = computeIndirectRoutes(
      localNodeKeyHex: localNodeKeyHex,
      activeEdges: activeEdges,
      nodeIdByKey: nodeIdByKey,
    );

    final edgesToAdd = desiredNeighbors.difference(connectedNeighbors);
    final edgesToDrop = connectedNeighbors.difference(desiredNeighbors);

    return MeshTopologyPlan(
      allNodes: vertices,
      targetEdges: targetEdges,
      activeEdges: activeEdges,
      visibleEdges: visibleTierByEdge.keys.toSet(),
      desiredNeighbors: desiredNeighbors,
      connectedNeighbors: connectedNeighbors,
      connectablePeers: localConnectable,
      indirectRoutes: indirectRoutes,
      edgesToAdd: edgesToAdd,
      edgesToDrop: edgesToDrop,
      isTargetConnected: isTargetConnected,
      targetDiameter: targetDiameter,
    );
  }

  /// Safety invariant for smooth make-before-break reconfiguration:
  /// returns true ONLY if `a` and `b` remain connected via another path in [activeEdges]
  /// if the direct edge `(a, b)` is removed.
  static bool canSafelyDropEdge(
    Set<MeshEdge> activeEdges,
    String a,
    String b,
  ) {
    if (a == b) return true;
    final drop = MeshEdge(a, b);
    final adj = <String, List<String>>{};
    for (final e in activeEdges) {
      if (e == drop) continue;
      adj.putIfAbsent(e.a, () => <String>[]).add(e.b);
      adj.putIfAbsent(e.b, () => <String>[]).add(e.a);
    }
    final visited = <String>{a};
    final queue = Queue<String>()..add(a);
    while (queue.isNotEmpty) {
      final cur = queue.removeFirst();
      if (cur == b) return true;
      for (final nxt in adj[cur] ?? const <String>[]) {
        if (visited.add(nxt)) {
          queue.addLast(nxt);
        }
      }
    }
    return false;
  }

  /// Shortest-path BFS over [activeEdges] returning every multi-hop peer (`hops >= 2`)
  /// and its deterministic next-hop direct neighbor.
  static Map<String, MeshIndirectRoute> computeIndirectRoutes({
    required String localNodeKeyHex,
    required Set<MeshEdge> activeEdges,
    Map<String, String> nodeIdByKey = const <String, String>{},
  }) {
    if (localNodeKeyHex.isEmpty) return const <String, MeshIndirectRoute>{};
    final adj = <String, List<String>>{};
    for (final e in activeEdges) {
      adj.putIfAbsent(e.a, () => <String>[]).add(e.b);
      adj.putIfAbsent(e.b, () => <String>[]).add(e.a);
    }
    for (final list in adj.values) {
      list.sort();
    }

    final hopsByKey = <String, int>{localNodeKeyHex: 0};
    final nextHopByKey = <String, String>{};
    final queue = Queue<String>()..add(localNodeKeyHex);

    while (queue.isNotEmpty) {
      final cur = queue.removeFirst();
      final curHops = hopsByKey[cur]!;
      for (final nxt in adj[cur] ?? const <String>[]) {
        if (hopsByKey.containsKey(nxt)) continue;
        hopsByKey[nxt] = curHops + 1;
        nextHopByKey[nxt] = cur == localNodeKeyHex ? nxt : nextHopByKey[cur]!;
        queue.addLast(nxt);
      }
    }

    final routes = <String, MeshIndirectRoute>{};
    for (final entry in hopsByKey.entries) {
      if (entry.value < 2) continue;
      final key = entry.key;
      final nh = nextHopByKey[key]!;
      routes[key] = MeshIndirectRoute(
        nodeKeyHex: key,
        nodeId: nodeIdByKey[key],
        hops: entry.value,
        nextHopKeyHex: nh,
        nextHopNodeId: nodeIdByKey[nh],
      );
    }
    return routes;
  }

  static int _compareBackboneCandidates(
    _WeightedCandidate x,
    _WeightedCandidate y,
  ) {
    if (x.tier != y.tier) return y.tier.compareTo(x.tier);
    if (x.fastCount != y.fastCount) return y.fastCount.compareTo(x.fastCount);
    if (x.minCapacity != y.minCapacity) {
      return y.minCapacity.compareTo(x.minCapacity);
    }
    if (x.pairHash != y.pairHash) return x.pairHash.compareTo(y.pairHash);
    return x.edge.compareTo(y.edge);
  }

  static Map<String, Map<String, int>> _allPairsHopDistances(
    List<String> vertices,
    Map<String, List<String>> adj,
  ) {
    final result = <String, Map<String, int>>{};
    for (final src in vertices) {
      final dist = <String, int>{src: 0};
      final q = Queue<String>()..add(src);
      while (q.isNotEmpty) {
        final cur = q.removeFirst();
        final d = dist[cur]!;
        for (final nxt in adj[cur] ?? const <String>[]) {
          if (!dist.containsKey(nxt)) {
            dist[nxt] = d + 1;
            q.addLast(nxt);
          }
        }
      }
      result[src] = dist;
    }
    return result;
  }
}

class _UnionFind {
  _UnionFind(Iterable<String> items)
    : _parent = <String, String>{for (final x in items) x: x};

  final Map<String, String> _parent;

  String find(String x) {
    var root = x;
    while (_parent[root] != root) {
      root = _parent[root]!;
    }
    var cur = x;
    while (cur != root) {
      final next = _parent[cur]!;
      _parent[cur] = root;
      cur = next;
    }
    return root;
  }

  bool connected(String a, String b) => find(a) == find(b);

  void union(String a, String b) {
    final ra = find(a);
    final rb = find(b);
    if (ra == rb) return;
    if (ra.compareTo(rb) < 0) {
      _parent[rb] = ra;
    } else {
      _parent[ra] = rb;
    }
  }
}
