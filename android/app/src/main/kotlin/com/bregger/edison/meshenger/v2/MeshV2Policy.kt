package com.bregger.edison.meshenger.v2

import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.security.MessageDigest

/**
 * Pure, unit-testable advertisement wire codec and link-ownership policy for
 * Meshenger's v2 pure-Bluetooth transport (Classic EDR + BLE L2CAP CoC + 2M PHY GATT).
 */
object MeshV2Policy {
  const val MESH_MFG_ID = 0xFFE0
  const val TELEMETRY_MFG_ID = 0xFFE1

  // 4-byte magic identifying v2 advertisements ("MSH2").
  val ADV_MAGIC = byteArrayOf(0x4D, 0x53, 0x48, 0x32)

  // Capability flags in byte 22 of the 23-byte v2 scan response payload.
  const val CAP_2M_PHY = 1 shl 0
  const val CAP_L2CAP_COC = 1 shl 1
  const val CAP_CONSTRAINED = 1 shl 2
  const val CAP_SLOTS_FULL = 1 shl 3

  // Bearer priority ranking: higher wins when upgrading or deduplicating links.
  // Pure unbonded BLE only (zero Classic pairing prompts):
  // Pipelined 2M PHY 495B-DLE GATT (~85-92 KB/s) > AOSP 10-credit L2CAP CoC (~48 KB/s).
  const val BEARER_L2CAP = 1
  const val BEARER_GATT = 2

  const val ADV_PAYLOAD_BYTES = 23

  data class ParsedAdvert(
    val nodeKeyHex: String,
    val dbHash64: Long,
    val l2capPsm: Int,
    val caps: Int,
  ) {
    val supports2mPhy: Boolean get() = (caps and CAP_2M_PHY) != 0
    val supportsL2cap: Boolean get() = (caps and CAP_L2CAP_COC) != 0 && l2capPsm in 0x0080..0x00FF
    val isConstrainedHardware: Boolean get() = (caps and CAP_CONSTRAINED) != 0
    val slotsFull: Boolean get() = (caps and CAP_SLOTS_FULL) != 0
  }

  /**
   * Derives a stable 8-byte key from a node's string identity (UUID or custom test id).
   * Using SHA-256 truncated to 64 bits avoids collisions while fitting inside
   * a legacy 31-byte BLE scan response alongside the 8-byte DB hash and L2CAP PSM.
   */
  fun nodeKeyBytes(nodeId: String): ByteArray {
    val digest = MessageDigest.getInstance("SHA-256").digest(nodeId.toByteArray(Charsets.UTF_8))
    return digest.copyOfRange(0, 8)
  }

  fun nodeKeyHex(nodeId: String): String =
    nodeKeyBytes(nodeId).joinToString("") { "%02x".format(it.toInt() and 0xFF) }

  /**
   * 4-byte primary advertisement tag (carried in 0xFFE1 manufacturer data) so
   * scanners can immediately drop self-advertisements before scan responses merge.
   */
  fun buildPrimaryNodeTag(nodeId: String): ByteArray =
    nodeKeyBytes(nodeId).copyOfRange(0, 4)

  /**
   * Builds the 23-byte v2 scan response payload (fits inside legacy 31-byte BLE AD).
   *
   * Layout:
   *   [0..3]   "MSH2"
   *   [4..11]  8-byte nodeKey (SHA-256 prefix of nodeId)
   *   [12..19] 8-byte big-endian DB hash
   *   [20..21] 2-byte big-endian LE L2CAP PSM (0 when unsupported)
   *   [22]     1-byte capability bitmask
   */
  fun buildScanResponsePayload(
    nodeId: String,
    dbHashBytes: ByteArray,
    l2capPsm: Int,
    caps: Int,
  ): ByteArray {
    val out = ByteArray(ADV_PAYLOAD_BYTES)
    System.arraycopy(ADV_MAGIC, 0, out, 0, 4)
    val key = nodeKeyBytes(nodeId)
    System.arraycopy(key, 0, out, 4, 8)
    val hashLen = minOf(dbHashBytes.size, 8)
    if (hashLen > 0) {
      System.arraycopy(dbHashBytes, 0, out, 12 + (8 - hashLen), hashLen)
    }
    val clampedPsm = l2capPsm.coerceIn(0, 0xFFFF)
    out[20] = ((clampedPsm ushr 8) and 0xFF).toByte()
    out[21] = (clampedPsm and 0xFF).toByte()
    out[22] = (caps and 0xFF).toByte()
    return out
  }

  fun parseScanResponsePayload(raw: ByteArray?): ParsedAdvert? {
    if (raw == null || raw.size < ADV_PAYLOAD_BYTES) return null
    for (i in 0 until 4) {
      if (raw[i] != ADV_MAGIC[i]) return null
    }
    val keyHex = buildString(16) {
      for (i in 4 until 12) {
        append("%02x".format(raw[i].toInt() and 0xFF))
      }
    }
    val buf = ByteBuffer.wrap(raw, 12, 10).order(ByteOrder.BIG_ENDIAN)
    val dbHash64 = buf.long
    val psm = buf.short.toInt() and 0xFFFF
    val caps = raw[22].toInt() and 0xFF
    return ParsedAdvert(
      nodeKeyHex = keyHex,
      dbHash64 = dbHash64,
      l2capPsm = psm,
      caps = caps,
    )
  }

  /**
   * Symmetric 32-bit FNV-1a hash of an unordered pair of keys, identical on both endpoints.
   */
  fun pairHash32(keyA: String, keyB: String): Int {
    val first = if (keyA <= keyB) keyA else keyB
    val second = if (keyA <= keyB) keyB else keyA
    var h = 0x811c9dc5.toInt()
    for (i in first.indices) {
      h = h xor (first[i].code and 0xFF)
      h = h * 0x01000193
    }
    h = h xor ':'.code
    h = h * 0x01000193
    for (i in second.indices) {
      h = h xor (second[i].code and 0xFF)
      h = h * 0x01000193
    }
    return h
  }

  /**
   * Deterministic, balanced link-initiator election for a peer pair so both sides never
   * open crossed connections and outbound/inbound load distributes evenly (~50/50) across
   * any number of peers instead of piling onto the lowest/highest nodeKey.
   *
   * Rules:
   * - If exactly one side has modern API >= 29 BLE stack (`supportsL2cap`) and the other is
   *   legacy API <= 28, the newer side initiates to the legacy side.
   * - Otherwise, both endpoints compute the symmetric FNV-1a parity of `(minKey, maxKey)`:
   *   even parity -> smaller key initiates; odd parity -> larger key initiates.
   */
  fun shouldInitiate(
    localNodeKeyHex: String,
    remoteNodeKeyHex: String,
    localSupportsL2cap: Boolean,
    remoteSupportsL2cap: Boolean,
  ): Boolean {
    if (localNodeKeyHex == remoteNodeKeyHex) return false
    if (localSupportsL2cap != remoteSupportsL2cap) {
      return localSupportsL2cap
    }
    val parity = pairHash32(localNodeKeyHex, remoteNodeKeyHex) and 1
    return if (parity == 0) {
      localNodeKeyHex < remoteNodeKeyHex
    } else {
      localNodeKeyHex > remoteNodeKeyHex
    }
  }

  /**
   * Selects the preferred bearer when initiating a connection to a discovered peer.
   * Uses Pipelined 2M PHY DLE-aligned GATT for all unbonded BLE pairs (beats AOSP's
   * 10-credit L2CAP CoC by ~75% throughput and avoids a second companion GATT ACL).
   */
  fun selectInitiatorBearer(
    localSupportsL2cap: Boolean,
    remoteAdvert: ParsedAdvert,
  ): Int = BEARER_GATT

  /**
   * Decides whether an incoming or newly established candidate link should replace
   * an existing active link to the same peer nodeId.
   */
  fun shouldReplaceExistingLink(
    localNodeId: String,
    remoteNodeId: String,
    existingBearerRank: Int,
    existingIsOutbound: Boolean,
    candidateBearerRank: Int,
    candidateIsOutbound: Boolean,
    existingHealthy: Boolean,
  ): Boolean {
    if (!existingHealthy) return true
    if (candidateBearerRank != existingBearerRank) {
      return candidateBearerRank > existingBearerRank
    }
    if (candidateIsOutbound == existingIsOutbound) {
      // Newer connection of the same direction replaces stale one (peer may have restarted).
      return true
    }
    // Opposite directions of equal rank: deterministic balanced tie-breaker matching shouldInitiate.
    val localKey = nodeKeyHex(localNodeId)
    val remoteKey = nodeKeyHex(remoteNodeId)
    val parity = pairHash32(localKey, remoteKey) and 1
    val localShouldOwnOutbound = if (parity == 0) localKey < remoteKey else localKey > remoteKey
    return candidateIsOutbound == localShouldOwnOutbound
  }

  fun bearerName(rank: Int): String = when (rank) {
    BEARER_L2CAP -> "ble_l2cap"
    BEARER_GATT -> "ble_gatt"
    else -> "unknown"
  }
}
