package com.bregger.edison.meshenger.v2

import android.annotation.SuppressLint
import android.bluetooth.BluetoothGatt
import android.bluetooth.BluetoothSocket
import android.os.SystemClock
import java.io.BufferedInputStream
import java.io.BufferedOutputStream
import java.io.DataInputStream
import java.io.IOException
import java.util.ArrayDeque
import java.util.UUID
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong
import java.util.concurrent.locks.ReentrantLock
import kotlin.concurrent.withLock

/**
 * Unified full-duplex framed Bluetooth link used by [MeshTransportManager].
 * Concrete implementations back this with either a kernel-buffered [BluetoothSocket]
 * (BLE L2CAP CoC / Bluetooth Classic EDR RFCOMM) or a native [GattReliableChannel]
 * over persistent 2M PHY BLE GATT.
 */
interface MeshLink {
  val linkId: String
  val remoteAddress: String
  val bearerRank: Int
  val bearerName: String
  val isOutbound: Boolean
  val connectedAtMs: Long

  var peerNodeId: String?
  var peerNodeKeyHex: String?
  var txPhy: Int
  var rxPhy: Int
  var mtu: Int

  fun start()
  fun sendFrame(payload: ByteArray, highPriority: Boolean): Boolean
  fun isAlive(): Boolean
  fun close(reason: String)
  fun statsMap(): Map<String, Any?>
}

/**
 * Length-prefixed full-duplex stream link over a [BluetoothSocket]
 * (BLE L2CAP CoC on API 29+ or Bluetooth Classic EDR RFCOMM).
 */
class StreamMeshLink(
  override val remoteAddress: String,
  override val bearerRank: Int,
  override val isOutbound: Boolean,
  private val socket: BluetoothSocket,
  private val onFrameReceived: (MeshLink, ByteArray) -> Unit,
  private val onClosed: (MeshLink, String) -> Unit,
) : MeshLink {
  companion object {
    const val MAX_FRAME_BYTES = 512 * 1024
    private const val STREAM_BUFFER_BYTES = 32 * 1024
    private const val FLUSH_THRESHOLD_BYTES = 8 * 1024
  }

  override val linkId: String = UUID.randomUUID().toString().take(8)
  override val bearerName: String = MeshV2Policy.bearerName(bearerRank)
  override val connectedAtMs: Long = SystemClock.elapsedRealtime()

  @Volatile override var peerNodeId: String? = null
  @Volatile override var peerNodeKeyHex: String? = null
  @Volatile override var txPhy: Int = if (bearerRank == MeshV2Policy.BEARER_RFCOMM) 0 else 1
  @Volatile override var rxPhy: Int = if (bearerRank == MeshV2Policy.BEARER_RFCOMM) 0 else 1
  @Volatile override var mtu: Int = try {
    if (android.os.Build.VERSION.SDK_INT >= android.os.Build.VERSION_CODES.M) {
      socket.maxTransmitPacketSize
    } else {
      1024
    }
  } catch (_: Throwable) {
    1024
  }

  @Volatile var companionGatt: BluetoothGatt? = null

  private val closed = AtomicBoolean(false)
  private val txLock = ReentrantLock()
  private val txSignal = txLock.newCondition()
  private val highQueue = ArrayDeque<ByteArray>()
  private val bulkQueue = ArrayDeque<ByteArray>()

  val bytesSent = AtomicLong(0)
  val bytesReceived = AtomicLong(0)
  val framesSent = AtomicLong(0)
  val framesReceived = AtomicLong(0)
  @Volatile var lastActivityAtMs: Long = connectedAtMs

  private val rxThread = Thread(::rxLoop, "StreamRx-$bearerName-$linkId").apply {
    isDaemon = true
    priority = Thread.NORM_PRIORITY + 1
  }

  private val txThread = Thread(::txLoop, "StreamTx-$bearerName-$linkId").apply {
    isDaemon = true
    priority = Thread.NORM_PRIORITY + 1
  }

  override fun start() {
    if (closed.get()) return
    rxThread.start()
    txThread.start()
  }

  override fun sendFrame(payload: ByteArray, highPriority: Boolean): Boolean {
    if (closed.get() || payload.isEmpty() || payload.size > MAX_FRAME_BYTES) return false
    txLock.withLock {
      if (closed.get()) return false
      if (highPriority) {
        highQueue.addLast(payload)
      } else {
        bulkQueue.addLast(payload)
      }
      txSignal.signalAll()
    }
    return true
  }

  override fun isAlive(): Boolean = !closed.get() && socket.isConnected

  @SuppressLint("MissingPermission")
  override fun close(reason: String) {
    if (!closed.compareAndSet(false, true)) return
    txLock.withLock {
      highQueue.clear()
      bulkQueue.clear()
      txSignal.signalAll()
    }
    val gatt = companionGatt
    companionGatt = null
    try { gatt?.disconnect() } catch (_: Throwable) {}
    try { gatt?.close() } catch (_: Throwable) {}
    try { socket.close() } catch (_: Throwable) {}
    txThread.interrupt()
    rxThread.interrupt()
    onClosed(this, reason)
  }

  override fun statsMap(): Map<String, Any?> = mapOf(
    "linkId" to linkId,
    "peerNodeId" to peerNodeId,
    "remoteAddress" to remoteAddress,
    "bearer" to bearerName,
    "bearerRank" to bearerRank,
    "role" to if (isOutbound) "outbound" else "inbound",
    "txPhy" to txPhy,
    "rxPhy" to rxPhy,
    "mtu" to mtu,
    "bytesSent" to bytesSent.get(),
    "bytesReceived" to bytesReceived.get(),
    "framesSent" to framesSent.get(),
    "framesReceived" to framesReceived.get(),
    "retransmits" to 0L,
    "ageMs" to (SystemClock.elapsedRealtime() - connectedAtMs),
  )

  private fun txLoop() {
    val out = try {
      BufferedOutputStream(socket.outputStream, STREAM_BUFFER_BYTES)
    } catch (e: IOException) {
      close("tx_stream_open_failed:${e.message}")
      return
    }
    val lenBuf = ByteArray(4)
    try {
      while (!closed.get()) {
        var frame: ByteArray? = null
        txLock.withLock {
          while (!closed.get() && highQueue.isEmpty() && bulkQueue.isEmpty()) {
            txSignal.await(500L, TimeUnit.MILLISECONDS)
          }
          if (closed.get()) return
          frame = highQueue.pollFirst() ?: bulkQueue.pollFirst()
        }
        var buffered = 0
        while (frame != null && !closed.get()) {
          val payload = frame!!
          val len = payload.size
          lenBuf[0] = ((len ushr 24) and 0xFF).toByte()
          lenBuf[1] = ((len ushr 16) and 0xFF).toByte()
          lenBuf[2] = ((len ushr 8) and 0xFF).toByte()
          lenBuf[3] = (len and 0xFF).toByte()
          out.write(lenBuf)
          out.write(payload)
          bytesSent.addAndGet(len.toLong())
          framesSent.incrementAndGet()
          lastActivityAtMs = SystemClock.elapsedRealtime()
          buffered += 4 + len

          // Drain any queued frames immediately before flushing to coalesce bursts
          // into large kernel writes while keeping single-frame latency at zero.
          frame = if (buffered >= FLUSH_THRESHOLD_BYTES) {
            out.flush()
            buffered = 0
            txLock.withLock { highQueue.pollFirst() ?: bulkQueue.pollFirst() }
          } else {
            txLock.withLock { highQueue.pollFirst() ?: bulkQueue.pollFirst() }
          }
        }
        if (buffered > 0) {
          out.flush()
        }
      }
    } catch (_: InterruptedException) {
      if (!closed.get()) close("tx_interrupted")
    } catch (e: Throwable) {
      close("tx_error:${e.javaClass.simpleName}:${e.message}")
    }
  }

  private fun rxLoop() {
    val input = try {
      DataInputStream(BufferedInputStream(socket.inputStream, STREAM_BUFFER_BYTES))
    } catch (e: IOException) {
      close("rx_stream_open_failed:${e.message}")
      return
    }
    try {
      while (!closed.get()) {
        val len = input.readInt()
        if (len <= 0 || len > MAX_FRAME_BYTES) {
          close("rx_invalid_frame_len:$len")
          return
        }
        val payload = ByteArray(len)
        input.readFully(payload)
        bytesReceived.addAndGet(len.toLong())
        framesReceived.incrementAndGet()
        lastActivityAtMs = SystemClock.elapsedRealtime()
        onFrameReceived(this, payload)
      }
    } catch (e: Throwable) {
      if (!closed.get()) {
        close("rx_closed:${e.javaClass.simpleName}:${e.message}")
      }
    }
  }
}

/**
 * Persistent full-duplex reliable BLE GATT link powered by [GattReliableChannel].
 * Works identically for outbound GATT clients (WNR TX, Notify RX) and inbound GATT
 * server sessions (Notify TX, WNR RX).
 */
class GattMeshLink(
  override val remoteAddress: String,
  override val isOutbound: Boolean,
  initialMtu: Int,
  private val sendRawPacket: (ByteArray) -> Boolean,
  private val onFrameReceived: (MeshLink, ByteArray) -> Unit,
  private val onDisconnectTransport: () -> Unit,
  private val onClosed: (MeshLink, String) -> Unit,
  private val rxWindowCredits: Int = GattReliableChannel.DEFAULT_RX_CREDITS,
  private val extraStats: (() -> Map<String, Any?>)? = null,
) : MeshLink {
  override val linkId: String = UUID.randomUUID().toString().take(8)
  override val bearerRank: Int = MeshV2Policy.BEARER_GATT
  override val bearerName: String = MeshV2Policy.bearerName(bearerRank)
  override val connectedAtMs: Long = SystemClock.elapsedRealtime()

  @Volatile override var peerNodeId: String? = null
  @Volatile override var peerNodeKeyHex: String? = null
  @Volatile override var txPhy: Int = 1
  @Volatile override var rxPhy: Int = 1
  @Volatile override var mtu: Int = initialMtu
  @Volatile var lastActivityAtMs: Long = connectedAtMs

  private val closed = AtomicBoolean(false)

  val channel: GattReliableChannel = GattReliableChannel(
    linkLabel = "${if (isOutbound) "C" else "S"}-$linkId",
    initialMaxPacketBytes = (initialMtu - 3).coerceIn(20, GattReliableChannel.MAX_DLE_PACKET_BYTES),
    sendRawPacket = { pkt ->
      if (closed.get()) false else sendRawPacket(pkt)
    },
    onFrameReceived = { frame ->
      lastActivityAtMs = SystemClock.elapsedRealtime()
      onFrameReceived(this, frame)
    },
    onChannelFailed = { reason ->
      close("channel_failed:$reason")
    },
    rxWindowCredits = rxWindowCredits,
  )

  fun updateMtu(newMtu: Int) {
    mtu = newMtu
    channel.updateMaxPacketBytes((newMtu - 3).coerceIn(20, GattReliableChannel.MAX_DLE_PACKET_BYTES))
  }

  fun onRawPacketReceived(raw: ByteArray) {
    if (closed.get()) return
    lastActivityAtMs = SystemClock.elapsedRealtime()
    channel.onPacketReceived(raw)
  }

  override fun start() {
    if (!closed.get()) {
      channel.start()
    }
  }

  override fun sendFrame(payload: ByteArray, highPriority: Boolean): Boolean {
    if (closed.get()) return false
    lastActivityAtMs = SystemClock.elapsedRealtime()
    return channel.enqueueFrame(payload, highPriority)
  }

  override fun isAlive(): Boolean = !closed.get() && !channel.isClosed()

  override fun close(reason: String) {
    if (!closed.compareAndSet(false, true)) return
    channel.close()
    try {
      onDisconnectTransport()
    } catch (_: Throwable) {}
    onClosed(this, reason)
  }

  /**
   * Closes the logical reliable channel and notifies listeners without disconnecting
   * the underlying BLE ACL (used when a client re-subscribes CCCD on a reused ACL).
   */
  fun closeWithoutDisconnect(reason: String) {
    if (!closed.compareAndSet(false, true)) return
    channel.close()
    onClosed(this, reason)
  }

  override fun statsMap(): Map<String, Any?> {
    val map = LinkedHashMap<String, Any?>()
    map["linkId"] = linkId
    map["peerNodeId"] = peerNodeId
    map["remoteAddress"] = remoteAddress
    map["bearer"] = bearerName
    map["bearerRank"] = bearerRank
    map["role"] = if (isOutbound) "outbound" else "inbound"
    map["txPhy"] = txPhy
    map["rxPhy"] = rxPhy
    map["mtu"] = mtu
    map["maxPacketBytes"] = channel.maxPacketBytes
    map["bytesSent"] = channel.bytesSent.get()
    map["bytesReceived"] = channel.bytesReceived.get()
    map["framesSent"] = channel.framesSent.get()
    map["framesReceived"] = channel.framesReceived.get()
    map["retransmits"] = channel.retransmits.get()
    map["lastRttMs"] = channel.lastRttMs
    map["ageMs"] = SystemClock.elapsedRealtime() - connectedAtMs
    extraStats?.invoke()?.let { map.putAll(it) }
    return map
  }
}
