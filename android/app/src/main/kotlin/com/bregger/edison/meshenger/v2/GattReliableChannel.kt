package com.bregger.edison.meshenger.v2

import java.io.ByteArrayOutputStream
import java.util.ArrayDeque
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong
import java.util.concurrent.locks.ReentrantLock
import kotlin.concurrent.withLock

/**
 * Native sliding-window reliable message stream over packet-oriented BLE GATT
 * (`WRITE_TYPE_NO_RESPONSE` client→server and unconfirmed `NOTIFY` server→client).
 *
 * Eliminates stop-and-wait round trips per chunk:
 * - Up to [MAX_WINDOW] packets in flight simultaneously (controller packs 4–6 DLE PDUs per CI).
 * - Single-packet fast path (`FLAG_START | FLAG_END`) adds only 4 bytes header and 0 control frames.
 * - Selective ACK (32-bit SACK bitmap) triggers immediate fast-retransmit of dropped packets.
 * - Two-lane priority queue ensures live chat frames preempt bulk catch-up batches.
 * - All reassembly happens natively off the UI thread; callers send/receive whole binary frames.
 */
class GattReliableChannel(
  private val linkLabel: String,
  initialMaxPacketBytes: Int,
  private val sendRawPacket: (ByteArray) -> Boolean,
  private val onFrameReceived: (ByteArray) -> Unit,
  private val onChannelFailed: (String) -> Unit,
  private val clockMs: () -> Long = { System.nanoTime() / 1_000_000L },
  private val retransmitBaseMs: Long = 150L,
  private val maxRetriesPerPacket: Int = 18,
  private val rxWindowCredits: Int = DEFAULT_RX_CREDITS,
  private val keepaliveIntervalMs: Long = DEFAULT_KEEPALIVE_INTERVAL_MS,
  private val deadLinkTimeoutMs: Long = DEFAULT_DEAD_LINK_TIMEOUT_MS,
  private val maxConsecutiveRawTxFailures: Int = DEFAULT_MAX_CONSECUTIVE_RAW_TX_FAILURES,
) {
  companion object {
    const val PKT_DATA: Byte = 0x01
    const val PKT_ACK: Byte = 0x02
    const val PKT_PING: Byte = 0x03
    const val PKT_PONG: Byte = 0x04

    const val FLAG_START: Int = 1 shl 0
    const val FLAG_END: Int = 1 shl 1
    const val FLAG_URGENT: Int = 1 shl 2

    const val DATA_HEADER_BYTES = 4
    const val ACK_PACKET_BYTES = 8
    const val MAX_WINDOW = 16
    const val DEFAULT_RX_CREDITS = 14
    const val LEGACY_RX_CREDITS = 12
    const val SACK_BITS = 32
    const val MAX_FRAME_BYTES = 512 * 1024
    const val ACK_STRIDE = 5
    const val DELAYED_ACK_MS = 10L
    const val MAX_DLE_PACKET_BYTES = 495
    const val DEFAULT_KEEPALIVE_INTERVAL_MS = 2_500L
    const val DEFAULT_DEAD_LINK_TIMEOUT_MS = 6_000L
    const val DEFAULT_MAX_CONSECUTIVE_RAW_TX_FAILURES = 160

    fun seqDiff(a: Int, b: Int): Int {
      val diff = (a - b) and 0xFFFF
      return if (diff >= 0x8000) diff - 0x10000 else diff
    }

    fun seqLt(a: Int, b: Int): Boolean = seqDiff(a, b) < 0
    fun seqGte(a: Int, b: Int): Boolean = seqDiff(a, b) >= 0
  }

  private data class OutboundFrame(
    val payload: ByteArray,
    val highPriority: Boolean,
    var offset: Int = 0,
    var started: Boolean = false,
  )

  private data class InFlightPacket(
    val seq: Int,
    val packet: ByteArray,
    val firstSentAtMs: Long,
    var lastSentAtMs: Long,
    var timeoutRetries: Int = 0,
    var totalRetries: Int = 0,
    var fastRetransmit: Boolean = false,
    var sacked: Boolean = false,
  )

  private data class BufferedChunk(
    val flags: Int,
    val data: ByteArray,
  )

  private val lock = ReentrantLock()
  private val txSignal = lock.newCondition()
  private val closed = AtomicBoolean(false)

  @Volatile var maxPacketBytes: Int = initialMaxPacketBytes.coerceIn(20, MAX_DLE_PACKET_BYTES)
    private set

  // Outbound queues & sliding window state (guarded by [lock]).
  private val highQueue = ArrayDeque<OutboundFrame>()
  private val bulkQueue = ArrayDeque<OutboundFrame>()
  private var activeFrame: OutboundFrame? = null
  private var nextTxSeq = 0
  private var txBaseSeq = 0
  // Start conservatively at LEGACY_RX_CREDITS until peer advertises its true credit capacity in PKT_ACK.
  private var peerWindow = LEGACY_RX_CREDITS
  private var cwnd = LEGACY_RX_CREDITS
  private val inFlight = LinkedHashMap<Int, InFlightPacket>()
  private var srttMs = 40L

  // Inbound reassembly & ACK state (guarded by [lock]).
  private var rxNextSeq = 0
  private val rxBuffer = HashMap<Int, BufferedChunk>()
  private val reassembly = ByteArrayOutputStream(4096)
  private var reassembling = false
  private var unackedRxPackets = 0
  private var ackImmediate = false
  private var ackDeadlineMs = Long.MAX_VALUE
  private var pendingPongToken: Int? = null
  private var pendingPingToken: Int? = null
  @Volatile private var lastRxAtMs: Long = clockMs()
  private var lastKeepaliveSentAtMs: Long = 0L
  private var keepaliveSeq: Int = 1
  private var consecutiveRawFailures: Int = 0

  // Diagnostics / telemetry counters.
  val bytesSent = AtomicLong(0)
  val bytesReceived = AtomicLong(0)
  val framesSent = AtomicLong(0)
  val framesReceived = AtomicLong(0)
  val retransmits = AtomicLong(0)
  @Volatile var lastRttMs: Long = 0L
    private set

  private val txThread = Thread(::txLoop, "GattTx-$linkLabel").apply {
    isDaemon = true
    priority = Thread.NORM_PRIORITY + 1
  }

  fun start() {
    if (!closed.get()) {
      val now = clockMs()
      lastRxAtMs = now
      lastKeepaliveSentAtMs = now
      txThread.start()
    }
  }

  fun updateMaxPacketBytes(newMax: Int) {
    maxPacketBytes = newMax.coerceIn(20, MAX_DLE_PACKET_BYTES)
  }

  fun enqueueFrame(payload: ByteArray, highPriority: Boolean): Boolean {
    if (closed.get() || payload.isEmpty() || payload.size > MAX_FRAME_BYTES) return false
    lock.withLock {
      if (closed.get()) return false
      val frame = OutboundFrame(payload = payload, highPriority = highPriority)
      if (highPriority) {
        highQueue.addLast(frame)
      } else {
        bulkQueue.addLast(frame)
      }
      txSignal.signalAll()
    }
    return true
  }

  fun sendPing(token: Int) {
    if (closed.get()) return
    lock.withLock {
      pendingPingToken = token
      txSignal.signalAll()
    }
  }

  fun isClosed(): Boolean = closed.get()

  fun close() {
    if (!closed.compareAndSet(false, true)) return
    lock.withLock {
      highQueue.clear()
      bulkQueue.clear()
      activeFrame = null
      inFlight.clear()
      rxBuffer.clear()
      txSignal.signalAll()
    }
    txThread.interrupt()
  }

  /**
   * Called from Android's GATT callback thread whenever a raw BLE packet arrives.
   */
  fun onPacketReceived(raw: ByteArray) {
    if (closed.get() || raw.isEmpty()) return
    val now = clockMs()
    lastRxAtMs = now
    when (raw[0]) {
      PKT_DATA -> handleDataPacket(raw, now)
      PKT_ACK -> handleAckPacket(raw, now)
      PKT_PING -> handlePingPacket(raw)
      PKT_PONG -> handlePongPacket(raw)
    }
  }

  private fun handlePingPacket(raw: ByteArray) {
    if (raw.size < 5) return
    val token = readInt32(raw, 1)
    lock.withLock {
      pendingPongToken = token
      txSignal.signalAll()
    }
  }

  private fun handlePongPacket(raw: ByteArray) {
    if (raw.size < 5) return
    // Keepalive confirmed.
  }

  private fun handleAckPacket(raw: ByteArray, now: Long) {
    if (raw.size < ACK_PACKET_BYTES) return
    val cumAck = readU16(raw, 1)
    val credits = (raw[3].toInt() and 0xFF).coerceIn(4, 32)
    val sackBitmap = readInt32(raw, 4)

    lock.withLock {
      peerWindow = credits

      // Remove cumulatively acknowledged packets.
      val iter = inFlight.entries.iterator()
      var progressed = false
      while (iter.hasNext()) {
        val entry = iter.next()
        if (seqLt(entry.key, cumAck)) {
          val pkt = entry.value
          if (pkt.totalRetries == 0) {
            val sample = (now - pkt.firstSentAtMs).coerceAtLeast(1L)
            lastRttMs = sample
            srttMs = ((srttMs * 3) + sample) / 4
          }
          iter.remove()
          progressed = true
        }
      }
      if (seqGte(cumAck, txBaseSeq)) {
        txBaseSeq = cumAck
      }
      if (progressed && sackBitmap == 0 && cwnd < minOf(peerWindow, MAX_WINDOW)) {
        cwnd = (cwnd + 1).coerceAtMost(minOf(peerWindow, MAX_WINDOW))
      }

      // Process SACK bitmap: mark received out-of-order packets and trigger fast-retransmit for holes.
      var highestSackedSeq: Int? = null
      if (sackBitmap != 0) {
        for (bit in 0 until SACK_BITS) {
          if ((sackBitmap and (1 shl bit)) != 0) {
            val sackedSeq = (cumAck + 1 + bit) and 0xFFFF
            inFlight[sackedSeq]?.sacked = true
            highestSackedSeq = sackedSeq
          }
        }
        if (highestSackedSeq != null) {
          var triggeredFast = false
          for ((seq, pkt) in inFlight) {
            if (!pkt.sacked && seqLt(seq, highestSackedSeq) && now - pkt.lastSentAtMs >= 45L) {
              pkt.fastRetransmit = true
              triggeredFast = true
            }
          }
          if (triggeredFast) {
            cwnd = (cwnd - 2).coerceAtLeast(6)
          }
        }
      }
      if (progressed || sackBitmap != 0) {
        txSignal.signalAll()
      }
    }
  }

  private fun handleDataPacket(raw: ByteArray, now: Long) {
    if (raw.size <= DATA_HEADER_BYTES) return
    val seq = readU16(raw, 1)
    val flags = raw[3].toInt() and 0xFF
    val data = raw.copyOfRange(DATA_HEADER_BYTES, raw.size)
    bytesReceived.addAndGet(data.size.toLong())

    val completedFrames = ArrayList<ByteArray>(2)
    lock.withLock {
      val diff = seqDiff(seq, rxNextSeq)
      if (diff < 0) {
        // Already delivered; peer likely missed our ACK.
        ackImmediate = true
        ackDeadlineMs = now
        txSignal.signalAll()
        return
      }
      if (diff > SACK_BITS) {
        // Beyond receive window; request sync via ACK.
        ackImmediate = true
        ackDeadlineMs = now
        txSignal.signalAll()
        return
      }

      if (!rxBuffer.containsKey(seq)) {
        rxBuffer[seq] = BufferedChunk(flags, data)
      }

      var sawUrgentEnd = false
      while (true) {
        val next = rxBuffer.remove(rxNextSeq) ?: break
        rxNextSeq = (rxNextSeq + 1) and 0xFFFF
        unackedRxPackets++

        if ((next.flags and FLAG_START) != 0) {
          reassembly.reset()
          reassembling = true
        }
        if (reassembling) {
          if (reassembly.size() + next.data.size > MAX_FRAME_BYTES) {
            reassembly.reset()
            reassembling = false
          } else {
            reassembly.write(next.data)
            if ((next.flags and FLAG_END) != 0) {
              completedFrames.add(reassembly.toByteArray())
              reassembly.reset()
              reassembling = false
              if ((next.flags and FLAG_URGENT) != 0) {
                sawUrgentEnd = true
              }
            }
          }
        }
      }

      val hasOutOfOrderGap = rxBuffer.isNotEmpty()
      if (hasOutOfOrderGap || sawUrgentEnd || unackedRxPackets >= ACK_STRIDE) {
        ackImmediate = true
        ackDeadlineMs = now
        txSignal.signalAll()
      } else if (unackedRxPackets > 0 && ackDeadlineMs == Long.MAX_VALUE) {
        ackDeadlineMs = now + DELAYED_ACK_MS
        txSignal.signalAll()
      }
    }

    for (frame in completedFrames) {
      framesReceived.incrementAndGet()
      try {
        onFrameReceived(frame)
      } catch (_: Throwable) {
        // Keep transport alive if receiver handler throws.
      }
    }
  }

  private fun buildAckPacketLocked(): ByteArray {
    val pkt = ByteArray(ACK_PACKET_BYTES)
    pkt[0] = PKT_ACK
    writeU16(pkt, 1, rxNextSeq)
    pkt[3] = rxWindowCredits.coerceIn(4, MAX_WINDOW).toByte()
    var bitmap = 0
    for (seq in rxBuffer.keys) {
      val offset = seqDiff(seq, rxNextSeq) - 1
      if (offset in 0 until SACK_BITS) {
        bitmap = bitmap or (1 shl offset)
      }
    }
    writeInt32(pkt, 4, bitmap)
    ackImmediate = false
    ackDeadlineMs = Long.MAX_VALUE
    unackedRxPackets = 0
    return pkt
  }

  private fun currentRtoMsLocked(): Long =
    maxOf(retransmitBaseMs, srttMs * 3L).coerceIn(80L, 600L)

  private fun txLoop() {
    while (!closed.get()) {
      var packetToSend: ByteArray? = null
      var sentInFlight: InFlightPacket? = null
      var isControl = false
      var waitMs = 250L
      var failureReason: String? = null

      lock.withLock {
        if (closed.get()) return
        val now = clockMs()

        // 0. Enforce dead-link RX timeout and schedule zero-overhead idle keepalive pings.
        // Every received DATA, ACK, PING, or PONG refreshes [lastRxAtMs], so active links
        // never emit extra keepalive traffic while silently-killed GATT servers are evicted
        // cleanly within [deadLinkTimeoutMs].
        if (deadLinkTimeoutMs > 0L && (now - lastRxAtMs) >= deadLinkTimeoutMs) {
          if (closed.compareAndSet(false, true)) {
            failureReason = "keepalive_timeout"
          }
          return@withLock
        }
        if (keepaliveIntervalMs > 0L &&
          pendingPingToken == null &&
          (now - lastRxAtMs) >= keepaliveIntervalMs &&
          (now - lastKeepaliveSentAtMs) >= keepaliveIntervalMs
        ) {
          pendingPingToken = keepaliveSeq++
          lastKeepaliveSentAtMs = now
        }

        // 1. Control packets (ACK / PONG / PING) always go first.
        if (ackImmediate || (unackedRxPackets > 0 && now >= ackDeadlineMs)) {
          packetToSend = buildAckPacketLocked()
          isControl = true
        } else if (pendingPongToken != null) {
          val token = pendingPongToken!!
          pendingPongToken = null
          packetToSend = ByteArray(5).also {
            it[0] = PKT_PONG
            writeInt32(it, 1, token)
          }
          isControl = true
        } else if (pendingPingToken != null) {
          val token = pendingPingToken!!
          pendingPingToken = null
          packetToSend = ByteArray(5).also {
            it[0] = PKT_PING
            writeInt32(it, 1, token)
          }
          isControl = true
        } else {
          // 2. Check for fast-retransmit or timed-out packets in flight.
          val rto = currentRtoMsLocked()
          var retryPkt: InFlightPacket? = null
          var nextRetryWait = Long.MAX_VALUE
          for (pkt in inFlight.values) {
            if (pkt.sacked) continue
            if (pkt.fastRetransmit) {
              retryPkt = pkt
              break
            }
            val pktRto = (rto shl pkt.timeoutRetries.coerceAtMost(3)).coerceAtMost(1_000L)
            val elapsed = now - pkt.lastSentAtMs
            if (elapsed >= pktRto) {
              retryPkt = pkt
              break
            }
            val rem = pktRto - elapsed
            if (rem < nextRetryWait) nextRetryWait = rem
          }

          if (retryPkt != null) {
            val wasFast = retryPkt.fastRetransmit
            retryPkt.fastRetransmit = false
            retryPkt.lastSentAtMs = now
            retryPkt.totalRetries++
            if (!wasFast) {
              retryPkt.timeoutRetries++
              cwnd = (cwnd / 2).coerceAtLeast(4)
              if (retryPkt.timeoutRetries >= maxRetriesPerPacket) {
                if (closed.compareAndSet(false, true)) {
                  failureReason = "retransmit_limit_exceeded"
                }
                return@withLock
              }
            }
            retransmits.incrementAndGet()
            packetToSend = retryPkt.packet
            sentInFlight = retryPkt
          } else {
            // 3. Send next fresh packet if sliding window & congestion window have space.
            val windowLimit = minOf(peerWindow, cwnd, MAX_WINDOW)
            val outstanding = seqDiff(nextTxSeq, txBaseSeq)
            if (outstanding < windowLimit) {
              if (activeFrame == null) {
                activeFrame = highQueue.pollFirst() ?: bulkQueue.pollFirst()
              }
              val frame = activeFrame
              if (frame != null) {
                val payloadCap = (maxPacketBytes - DATA_HEADER_BYTES).coerceAtLeast(16)
                val remaining = frame.payload.size - frame.offset
                val len = minOf(payloadCap, remaining)
                var flags = 0
                if (!frame.started) {
                  flags = flags or FLAG_START
                  frame.started = true
                }
                if (frame.offset + len >= frame.payload.size) {
                  flags = flags or FLAG_END
                }
                if (frame.highPriority) {
                  flags = flags or FLAG_URGENT
                }
                val seq = nextTxSeq
                nextTxSeq = (nextTxSeq + 1) and 0xFFFF
                val pkt = ByteArray(DATA_HEADER_BYTES + len)
                pkt[0] = PKT_DATA
                writeU16(pkt, 1, seq)
                pkt[3] = flags.toByte()
                System.arraycopy(frame.payload, frame.offset, pkt, DATA_HEADER_BYTES, len)
                frame.offset += len
                if (frame.offset >= frame.payload.size) {
                  activeFrame = null
                  framesSent.incrementAndGet()
                }
                val tracked = InFlightPacket(
                  seq = seq,
                  packet = pkt,
                  firstSentAtMs = now,
                  lastSentAtMs = now,
                )
                inFlight[seq] = tracked
                bytesSent.addAndGet(len.toLong())
                packetToSend = pkt
                sentInFlight = tracked
              }
            }

            if (packetToSend == null) {
              var wake = nextRetryWait
              if (ackDeadlineMs != Long.MAX_VALUE) {
                val ackWait = (ackDeadlineMs - now).coerceAtLeast(1L)
                if (ackWait < wake) wake = ackWait
              }
              if (keepaliveIntervalMs > 0L) {
                val sinceRx = (lastRxAtMs + keepaliveIntervalMs) - now
                val sincePing = (lastKeepaliveSentAtMs + keepaliveIntervalMs) - now
                val pingWait = maxOf(sinceRx, sincePing).coerceAtLeast(1L)
                if (pingWait < wake) wake = pingWait
              }
              if (deadLinkTimeoutMs > 0L) {
                val deadWait = ((lastRxAtMs + deadLinkTimeoutMs) - now).coerceAtLeast(1L)
                if (deadWait < wake) wake = deadWait
              }
              waitMs = if (wake == Long.MAX_VALUE) 250L else wake.coerceIn(1L, 250L)
              try {
                txSignal.await(waitMs, TimeUnit.MILLISECONDS)
              } catch (_: InterruptedException) {
                if (closed.get()) return
              }
            }
          }
        }
      }

      if (failureReason != null) {
        onChannelFailed(failureReason!!)
        return
      }

      val pkt = packetToSend ?: continue
      val ok = try {
        sendRawPacket(pkt)
      } catch (_: Throwable) {
        false
      }
      if (ok) {
        consecutiveRawFailures = 0
      } else if (!closed.get()) {
        consecutiveRawFailures++
        if ((maxConsecutiveRawTxFailures > 0 && consecutiveRawFailures >= maxConsecutiveRawTxFailures) ||
          (deadLinkTimeoutMs > 0L && (clockMs() - lastRxAtMs) >= deadLinkTimeoutMs)
        ) {
          if (closed.compareAndSet(false, true)) {
            onChannelFailed("raw_tx_failed")
          }
          return
        }
        if (!isControl) {
          // Transient BLE busy/queue full — back off briefly and immediately retry this packet.
          sentInFlight?.let { pktRef ->
            lock.withLock {
              if (inFlight[pktRef.seq] === pktRef) {
                pktRef.fastRetransmit = true
                txSignal.signalAll()
              }
            }
          }
          try {
            Thread.sleep(3L)
          } catch (_: InterruptedException) {
            if (closed.get()) return
          }
        } else {
          // Re-arm immediate ACK if a control send transiently failed.
          if (pkt[0] == PKT_ACK) {
            lock.withLock {
              ackImmediate = true
              txSignal.signalAll()
            }
          }
          try {
            Thread.sleep(3L)
          } catch (_: InterruptedException) {
            if (closed.get()) return
          }
        }
      }
    }
  }

  private fun writeU16(target: ByteArray, offset: Int, value: Int) {
    target[offset] = ((value ushr 8) and 0xFF).toByte()
    target[offset + 1] = (value and 0xFF).toByte()
  }

  private fun readU16(source: ByteArray, offset: Int): Int =
    ((source[offset].toInt() and 0xFF) shl 8) or (source[offset + 1].toInt() and 0xFF)

  private fun writeInt32(target: ByteArray, offset: Int, value: Int) {
    target[offset] = ((value ushr 24) and 0xFF).toByte()
    target[offset + 1] = ((value ushr 16) and 0xFF).toByte()
    target[offset + 2] = ((value ushr 8) and 0xFF).toByte()
    target[offset + 3] = (value and 0xFF).toByte()
  }

  private fun readInt32(source: ByteArray, offset: Int): Int =
    ((source[offset].toInt() and 0xFF) shl 24) or
      ((source[offset + 1].toInt() and 0xFF) shl 16) or
      ((source[offset + 2].toInt() and 0xFF) shl 8) or
      (source[offset + 3].toInt() and 0xFF)
}
