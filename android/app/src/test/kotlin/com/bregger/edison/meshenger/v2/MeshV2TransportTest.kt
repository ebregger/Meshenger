package com.bregger.edison.meshenger.v2

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.nio.ByteBuffer
import java.util.Random
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicReference

class MeshV2TransportTest {

  @Test
  fun scanResponsePayloadRoundTripsWithinLegacy31ByteLimit() {
    val nodeId = "5ed3e27e-32f6-4647-b01e-062a91b8cdd2"
    val hash = ByteBuffer.allocate(8).putLong(0x1122334455667788L).array()
    val caps = MeshV2Policy.CAP_2M_PHY or MeshV2Policy.CAP_L2CAP_COC or MeshV2Policy.CAP_CONSTRAINED

    val payload = MeshV2Policy.buildScanResponsePayload(
      nodeId = nodeId,
      dbHashBytes = hash,
      l2capPsm = 0x0081,
      caps = caps,
    )
    assertEquals(MeshV2Policy.ADV_PAYLOAD_BYTES, payload.size)
    // 23B payload + 4B AD framing (length+type+companyId) = 27B <= 31B legacy BLE limit.
    assertTrue(payload.size + 4 <= 31)

    val parsed = MeshV2Policy.parseScanResponsePayload(payload)
    assertNotNull(parsed)
    assertEquals(MeshV2Policy.nodeKeyHex(nodeId), parsed!!.nodeKeyHex)
    assertEquals(0x1122334455667788L, parsed.dbHash64)
    assertEquals(0x0081, parsed.l2capPsm)
    assertTrue(parsed.supports2mPhy)
    assertTrue(parsed.supportsL2cap)
    assertTrue(parsed.isConstrainedHardware)
    assertFalse(parsed.slotsFull)
  }

  @Test
  fun initiatorElectionIsStrictlyAsymmetricAndPrefersNewerApiForMixedPairs() {
    val keyA = MeshV2Policy.nodeKeyHex("node-alpha")
    val keyB = MeshV2Policy.nodeKeyHex("node-beta")

    // Both API >= 29 (L2CAP CoC): exactly one side initiates.
    val aInit = MeshV2Policy.shouldInitiate(keyA, keyB, true, true)
    val bInit = MeshV2Policy.shouldInitiate(keyB, keyA, true, true)
    assertTrue(aInit xor bInit)

    // Mixed API 35 (L2CAP) vs API 28 (no L2CAP): API 35 always initiates GATT to API 28.
    assertTrue(MeshV2Policy.shouldInitiate(keyA, keyB, localSupportsL2cap = true, remoteSupportsL2cap = false))
    assertFalse(MeshV2Policy.shouldInitiate(keyB, keyA, localSupportsL2cap = false, remoteSupportsL2cap = true))
  }

  @Test
  fun linkDeduplicationPromotesHigherBearerAndBreaksEqualTiesDeterministically() {
    // Higher bearer (Pipelined GATT over L2CAP) always replaces.
    assertTrue(
      MeshV2Policy.shouldReplaceExistingLink(
        localNodeId = "b-node",
        remoteNodeId = "a-node",
        existingBearerRank = MeshV2Policy.BEARER_L2CAP,
        existingIsOutbound = false,
        candidateBearerRank = MeshV2Policy.BEARER_GATT,
        candidateIsOutbound = true,
        existingHealthy = true,
      ),
    )
    assertFalse(
      MeshV2Policy.shouldReplaceExistingLink(
        localNodeId = "a-node",
        remoteNodeId = "b-node",
        existingBearerRank = MeshV2Policy.BEARER_GATT,
        existingIsOutbound = true,
        candidateBearerRank = MeshV2Policy.BEARER_L2CAP,
        candidateIsOutbound = false,
        existingHealthy = true,
      ),
    )

    // Equal rank crossed connects: both sides agree on exactly one outbound owner (balanced FNV-1a parity).
    val aReplacesWithOutbound = MeshV2Policy.shouldReplaceExistingLink(
      localNodeId = "a-node",
      remoteNodeId = "b-node",
      existingBearerRank = MeshV2Policy.BEARER_GATT,
      existingIsOutbound = false,
      candidateBearerRank = MeshV2Policy.BEARER_GATT,
      candidateIsOutbound = true,
      existingHealthy = true,
    )
    val bReplacesWithOutbound = MeshV2Policy.shouldReplaceExistingLink(
      localNodeId = "b-node",
      remoteNodeId = "a-node",
      existingBearerRank = MeshV2Policy.BEARER_GATT,
      existingIsOutbound = false,
      candidateBearerRank = MeshV2Policy.BEARER_GATT,
      candidateIsOutbound = true,
      existingHealthy = true,
    )
    assertTrue(aReplacesWithOutbound xor bReplacesWithOutbound)
  }

  @Test
  fun reliableChannelTransfersLargePayloadLosslesslyUnderPacketLoss() {
    val deliveryExec = Executors.newFixedThreadPool(2)
    val rng = Random(42L)
    val receivedOnB = CopyOnWriteArrayList<ByteArray>()
    val allDone = CountDownLatch(2)
    val dropsRemaining = AtomicInteger(18)

    lateinit var chA: GattReliableChannel
    lateinit var chB: GattReliableChannel

    chA = GattReliableChannel(
      linkLabel = "test-A",
      initialMaxPacketBytes = 509,
      sendRawPacket = { pkt ->
        val copy = pkt.copyOf()
        // Simulate ~15% loss on data packets to exercise SACK fast-retransmit.
        if (copy[0] == GattReliableChannel.PKT_DATA && dropsRemaining.get() > 0 && rng.nextInt(7) == 0) {
          dropsRemaining.decrementAndGet()
        } else {
          deliveryExec.execute { chB.onPacketReceived(copy) }
        }
        true
      },
      onFrameReceived = {},
      onChannelFailed = {},
      retransmitBaseMs = 30L,
    )

    chB = GattReliableChannel(
      linkLabel = "test-B",
      initialMaxPacketBytes = 509,
      sendRawPacket = { pkt ->
        val copy = pkt.copyOf()
        deliveryExec.execute { chA.onPacketReceived(copy) }
        true
      },
      onFrameReceived = { frame ->
        receivedOnB.add(frame)
        allDone.countDown()
      },
      onChannelFailed = {},
      retransmitBaseMs = 30L,
    )

    chA.start()
    chB.start()
    try {
      // Frame 1: small single-packet live push (110B).
      val smallFrame = ByteArray(110) { (it * 31).toByte() }
      // Frame 2: large 40 KiB bulk batch spanning ~80 BLE packets.
      val bigFrame = ByteArray(40 * 1024) { (it * 13 + 7).toByte() }

      assertTrue(chA.enqueueFrame(smallFrame, highPriority = true))
      assertTrue(chA.enqueueFrame(bigFrame, highPriority = false))

      assertTrue("Timed out waiting for reliable frames under packet loss", allDone.await(5, TimeUnit.SECONDS))
      assertEquals(2, receivedOnB.size)
      assertArrayEquals(smallFrame, receivedOnB[0])
      assertArrayEquals(bigFrame, receivedOnB[1])
      assertTrue("Expected retransmits during simulated packet loss", chA.retransmits.get() > 0)
    } finally {
      chA.close()
      chB.close()
      deliveryExec.shutdownNow()
    }
  }

  @Test
  fun reliableChannelHighPriorityPreemptsQueuedBulkFrames() {
    val deliveryExec = Executors.newSingleThreadExecutor()
    val received = CopyOnWriteArrayList<ByteArray>()
    val done = CountDownLatch(3)

    lateinit var chA: GattReliableChannel
    lateinit var chB: GattReliableChannel

    chA = GattReliableChannel(
      linkLabel = "prio-A",
      initialMaxPacketBytes = 128,
      sendRawPacket = { pkt ->
        val copy = pkt.copyOf()
        deliveryExec.execute { chB.onPacketReceived(copy) }
        true
      },
      onFrameReceived = {},
      onChannelFailed = {},
      retransmitBaseMs = 40L,
    )
    chB = GattReliableChannel(
      linkLabel = "prio-B",
      initialMaxPacketBytes = 128,
      sendRawPacket = { pkt ->
        val copy = pkt.copyOf()
        deliveryExec.execute { chA.onPacketReceived(copy) }
        true
      },
      onFrameReceived = { frame ->
        received.add(frame)
        done.countDown()
      },
      onChannelFailed = {},
      retransmitBaseMs = 40L,
    )

    // Enqueue 2 bulk frames and 1 high-priority frame BEFORE starting txThread.
    val bulk1 = ByteArray(300) { 0x11 }
    val bulk2 = ByteArray(300) { 0x22 }
    val urgent = ByteArray(40) { 0x7F }
    assertTrue(chA.enqueueFrame(bulk1, highPriority = false))
    assertTrue(chA.enqueueFrame(bulk2, highPriority = false))
    assertTrue(chA.enqueueFrame(urgent, highPriority = true))

    chA.start()
    chB.start()
    try {
      assertTrue(done.await(3, TimeUnit.SECONDS))
      // High-priority frame must arrive BEFORE queued bulk frames.
      assertArrayEquals(urgent, received[0])
      assertArrayEquals(bulk1, received[1])
      assertArrayEquals(bulk2, received[2])
    } finally {
      chA.close()
      chB.close()
      deliveryExec.shutdownNow()
    }
  }

  @Test
  fun reliableChannelKeepaliveKeepsLiveLinkUpAndEvictsSilentDeadPeer() {
    val deliveryExec = Executors.newSingleThreadExecutor()
    val peerDropped = AtomicBoolean(false)
    val failedReasonA = AtomicReference<String?>(null)
    val failedLatch = CountDownLatch(1)

    lateinit var chA: GattReliableChannel
    lateinit var chB: GattReliableChannel

    chA = GattReliableChannel(
      linkLabel = "ka-A",
      initialMaxPacketBytes = 128,
      sendRawPacket = { pkt ->
        if (!peerDropped.get()) {
          val copy = pkt.copyOf()
          deliveryExec.execute { chB.onPacketReceived(copy) }
        }
        true
      },
      onFrameReceived = {},
      onChannelFailed = { reason ->
        failedReasonA.set(reason)
        failedLatch.countDown()
      },
      keepaliveIntervalMs = 60L,
      deadLinkTimeoutMs = 200L,
    )
    chB = GattReliableChannel(
      linkLabel = "ka-B",
      initialMaxPacketBytes = 128,
      sendRawPacket = { pkt ->
        if (!peerDropped.get()) {
          val copy = pkt.copyOf()
          deliveryExec.execute { chA.onPacketReceived(copy) }
        }
        true
      },
      onFrameReceived = {},
      onChannelFailed = {},
      keepaliveIntervalMs = 60L,
      deadLinkTimeoutMs = 200L,
    )

    chA.start()
    chB.start()
    try {
      // Idle longer than deadLinkTimeoutMs: PING/PONG keepalives keep both sides alive.
      Thread.sleep(320L)
      assertFalse("Live idle channel must stay open via keepalive", chA.isClosed())
      assertNull(failedReasonA.get())

      // Now simulate silent remote process death (writes appear to succeed but no RX arrives).
      peerDropped.set(true)
      assertTrue(
        "Silent dead peer must trigger keepalive_timeout promptly",
        failedLatch.await(1, TimeUnit.SECONDS),
      )
      assertEquals("keepalive_timeout", failedReasonA.get())
    } finally {
      chA.close()
      chB.close()
      deliveryExec.shutdownNow()
    }
  }

  @Test
  fun reliableChannelFailsCleanlyOnContinuousRawTxFailure() {
    val failedReason = AtomicReference<String?>(null)
    val failedLatch = CountDownLatch(1)
    val ch = GattReliableChannel(
      linkLabel = "rawfail",
      initialMaxPacketBytes = 128,
      sendRawPacket = { false },
      onFrameReceived = {},
      onChannelFailed = { reason ->
        failedReason.set(reason)
        failedLatch.countDown()
      },
      keepaliveIntervalMs = 1_000L,
      deadLinkTimeoutMs = 5_000L,
      maxConsecutiveRawTxFailures = 8,
    )
    ch.enqueueFrame(ByteArray(32) { 0x42 }, highPriority = true)
    ch.start()
    try {
      assertTrue(failedLatch.await(2, TimeUnit.SECONDS))
      assertEquals("raw_tx_failed", failedReason.get())
    } finally {
      ch.close()
    }
  }
}
