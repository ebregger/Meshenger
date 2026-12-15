package com.bregger.edison.meshenger.v2

import android.Manifest
import android.annotation.SuppressLint
import android.app.Activity
import android.bluetooth.BluetoothAdapter
import android.bluetooth.BluetoothClass
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothGatt
import android.bluetooth.BluetoothGattCallback
import android.bluetooth.BluetoothGattCharacteristic
import android.bluetooth.BluetoothGattDescriptor
import android.bluetooth.BluetoothGattServer
import android.bluetooth.BluetoothGattServerCallback
import android.bluetooth.BluetoothGattService
import android.bluetooth.BluetoothManager
import android.bluetooth.BluetoothProfile
import android.bluetooth.BluetoothServerSocket
import android.bluetooth.BluetoothStatusCodes
import android.bluetooth.le.AdvertiseCallback
import android.bluetooth.le.AdvertiseData
import android.bluetooth.le.AdvertiseSettings
import android.bluetooth.le.AdvertisingSet
import android.bluetooth.le.AdvertisingSetCallback
import android.bluetooth.le.AdvertisingSetParameters
import android.bluetooth.le.BluetoothLeAdvertiser
import android.content.Context
import android.content.pm.PackageManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.ParcelUuid
import android.os.SystemClock
import android.util.Log
import androidx.annotation.RequiresApi
import io.flutter.plugin.common.EventChannel
import java.io.IOException
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.Semaphore
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong
import java.util.concurrent.atomic.AtomicReference
import java.util.concurrent.locks.ReentrantLock

/**
 * High-throughput, low-latency Pure-Bluetooth v2 transport engine.
 *
 * Maintains persistent, full-duplex, multi-peer links over the highest-bandwidth
 * pure-Bluetooth bearer available for each peer pair:
 *  1. Bluetooth Classic EDR RFCOMM (for already-bonded Android phones, ~200-280 KB/s)
 *  2. BLE L2CAP CoC (API 29+ zero-pairing over BLE RPA + 2M PHY boost, ~100-170 KB/s)
 *  3. Persistent Multi-Link Pipelined 2M PHY BLE GATT (API 24+ universal, ~60-120 KB/s)
 */
@SuppressLint("MissingPermission")
class MeshTransportManager(
  private val activity: Activity,
  private val emitEvent: (Map<String, Any?>) -> Unit,
) {
  companion object {
    private const val TAG = "NativeMeshService"
    val SERVICE_UUID: UUID = UUID.fromString("c7e4f1a2-9b3d-4a8e-a1f6-2d5e8b9c0a4f")
    val WRITE_CHAR_UUID: UUID = UUID.fromString("6b2e8f1a-4c9d-4e7b-b3a5-9f8e7d6c5b4a")
    val NOTIFY_CHAR_UUID: UUID = UUID.fromString("b9168cf8-4d57-466d-a6f6-4be440ce8025")
    val CCCD_UUID: UUID = UUID.fromString("00002902-0000-1000-8000-00805f9b34fb")
    val RFCOMM_UUID: UUID = UUID.fromString("a8c3d9e1-7f4b-4c2a-9e6d-1b8f5a3c2d7e")

    private const val MAX_INBOUND_GATT_CLIENTS = 6
    private const val CONNECT_TIMEOUT_MS = 6_000L

    // Reserved native wire-benchmark frame opcodes (handled directly in Kotlin).
    private const val BENCH_PING: Byte = 0x7A
    private const val BENCH_PONG: Byte = 0x7B
    private const val BENCH_BULK_DATA: Byte = 0x7C
    private const val BENCH_BULK_END: Byte = 0x7D
    private const val BENCH_BULK_ACK: Byte = 0x7E
  }

  private val mainHandler = Handler(Looper.getMainLooper())
  private val bluetoothManager: BluetoothManager
    get() = activity.getSystemService(Context.BLUETOOTH_SERVICE) as BluetoothManager
  private val adapter: BluetoothAdapter?
    get() = bluetoothManager.adapter

  private val started = AtomicBoolean(false)
  private val resetting = AtomicBoolean(false)
  private val destroyed = AtomicBoolean(false)

  @Volatile private var localNodeId: String = ""
  @Volatile private var localNodeKeyHex: String = ""
  @Volatile private var currentDbHash: ByteArray = ByteArray(8)
  @Volatile private var localL2capPsm: Int = 0
  @Volatile private var supports2mPhy: Boolean = false
  @Volatile private var supportsL2capCoc: Boolean = false
  @Volatile private var supportsClassicEdr: Boolean = false

  // BLE GATT Server + Advertiser state
  @Volatile private var gattServer: BluetoothGattServer? = null
  @Volatile private var gattServiceReady: Boolean = false
  @Volatile private var advertiser: BluetoothLeAdvertiser? = null
  @Volatile private var advertisingSet: AdvertisingSet? = null
  @Volatile private var advertisingSetCallback: AdvertisingSetCallback? = null
  @Volatile private var legacyAdvertiseCallback: AdvertiseCallback? = null
  @Volatile private var legacyAdvertiseSettings: AdvertiseSettings? = null
  private var pendingAdvUpdateRunnable: Runnable? = null

  // L2CAP CoC & Classic RFCOMM server sockets
  @Volatile private var l2capServerSocket: BluetoothServerSocket? = null
  @Volatile private var l2capAcceptThread: Thread? = null
  @Volatile private var rfcommServerSocket: BluetoothServerSocket? = null
  @Volatile private var rfcommAcceptThread: Thread? = null

  // Real BluetoothDevice cache captured directly from ScanResult.device (preserves LE address type!)
  private val scannedDevicesByMac = ConcurrentHashMap<String, BluetoothDevice>()

  // Active links and peer bindings
  private val linksById = ConcurrentHashMap<String, MeshLink>()
  private val linkByPeerNodeId = ConcurrentHashMap<String, MeshLink>()
  private val serverSessionsByMac = ConcurrentHashMap<String, GattServerSession>()
  private val connectingPeers = ConcurrentHashMap<String, Long>()
  private val nonMeshBondedMacs = ConcurrentHashMap<String, Long>()
  private val l2capFailureCounts = ConcurrentHashMap<String, Int>()

  // Serializes ONLY the brief HCI LE_Create_Connection initiation phase (never data transfer!).
  // Uses a Semaphore (not ReentrantLock) because connectGatt acquires on a worker thread and
  // releases asynchronously from Android's Binder / main thread onConnectionStateChange.
  private val leConnectInitiationSem = Semaphore(1, true)
  private val outboundMacs = ConcurrentHashMap.newKeySet<String>()
  private val connectExecutor = Executors.newCachedThreadPool { r ->
    Thread(r, "MeshV2Connect").apply { isDaemon = true }
  }

  // Native wire benchmark waiters
  private val benchSeqGen = AtomicInteger(1)
  private val pendingPings = ConcurrentHashMap<Int, CountDownLatch>()
  private val pendingPingRttUs = ConcurrentHashMap<Int, Long>()
  private val pendingBulkAcks = ConcurrentHashMap<Int, CountDownLatch>()
  private val pendingBulkResults = ConcurrentHashMap<Int, Pair<Int, Int>>() // (rxBytes, rxDurationUs)
  private data class BulkRxTracker(var firstAtNs: Long = 0L, var totalBytes: Int = 0)
  private val inboundBulkTrackers = ConcurrentHashMap<Int, BulkRxTracker>()

  private fun hasConnectPermission(): Boolean =
    Build.VERSION.SDK_INT < 31 ||
      activity.checkSelfPermission(Manifest.permission.BLUETOOTH_CONNECT) == PackageManager.PERMISSION_GRANTED

  private fun hasAdvertisePermission(): Boolean =
    Build.VERSION.SDK_INT < 31 ||
      activity.checkSelfPermission(Manifest.permission.BLUETOOTH_ADVERTISE) == PackageManager.PERMISSION_GRANTED

  fun cacheScannedDevice(device: BluetoothDevice) {
    val addr = device.address
    if (!addr.isNullOrBlank()) {
      scannedDevicesByMac[addr.uppercase()] = device
    }
  }

  private fun trace(event: String, fields: Map<String, Any?> = emptyMap()) {
    val parts = mutableListOf(
      "EVENT:$event",
      "MONO_MS:${SystemClock.elapsedRealtime()}",
      "WALL_MS:${System.currentTimeMillis()}",
    )
    for ((k, v) in fields) {
      if (v != null) parts.add("$k:$v")
    }
    Log.d(TAG, "[BLE_TRACE] ${parts.joinToString(" | ")}")
  }

  private fun emitOnMain(event: Map<String, Any?>) {
    if (destroyed.get()) return
    mainHandler.post {
      if (!destroyed.get()) {
        emitEvent(event)
      }
    }
  }

  fun startTransport(
    nodeId: String,
    dbHashBytes: ByteArray,
    onReady: (Map<String, Any?>) -> Unit,
    onError: (String, String) -> Unit,
  ) {
    if (destroyed.get()) {
      onError("DESTROYED", "Activity destroyed")
      return
    }
    if (!hasConnectPermission() || !hasAdvertisePermission()) {
      onError("BLUETOOTH_PERMISSION_REQUIRED", "Bluetooth permissions missing")
      return
    }
    val btAdapter = adapter
    if (btAdapter == null || !btAdapter.isEnabled) {
      onError("ADAPTER_OFF", "Bluetooth adapter unavailable or off")
      return
    }

    localNodeId = nodeId
    localNodeKeyHex = MeshV2Policy.nodeKeyHex(nodeId)
    if (dbHashBytes.isNotEmpty()) {
      currentDbHash = dbHashBytes.copyOf()
    }

    if (started.get() && gattServer != null && gattServiceReady) {
      updateAdvertiserHash(currentDbHash)
      onReady(localCapabilitiesMap(btAdapter))
      return
    }

    resetting.set(false)
    supports2mPhy = Build.VERSION.SDK_INT >= Build.VERSION_CODES.O && btAdapter.isLe2MPhySupported
    supportsL2capCoc = Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q

    // 1. Start BLE L2CAP CoC server (API 29+) so we have the dynamic PSM before advertising.
    startL2capServer(btAdapter)

    // 2. Start Bluetooth Classic EDR RFCOMM server (optional upgrade for bonded phones).
    startRfcommServer(btAdapter)

    // 3. Start multi-client BluetoothGattServer; start advertising once onServiceAdded fires.
    startGattServerAndAdvertise(btAdapter, onReady, onError)
  }

  private fun localCapabilitiesMap(btAdapter: BluetoothAdapter): Map<String, Any?> {
    val ownAddr = try { btAdapter.address ?: "" } catch (_: Throwable) { "" }
    return mapOf(
      "ownAddress" to ownAddr,
      "nodeKeyHex" to localNodeKeyHex,
      "l2capPsm" to localL2capPsm,
      "supports2mPhy" to supports2mPhy,
      "supportsL2capCoc" to supportsL2capCoc,
      "supportsClassicEdr" to supportsClassicEdr,
      "sdkInt" to Build.VERSION.SDK_INT,
    )
  }

  private fun currentCapFlags(): Int {
    var flags = 0
    if (supports2mPhy) flags = flags or MeshV2Policy.CAP_2M_PHY
    if (supportsL2capCoc && localL2capPsm > 0) flags = flags or MeshV2Policy.CAP_L2CAP_COC
    if (supportsClassicEdr) flags = flags or MeshV2Policy.CAP_CLASSIC_EDR
    if (serverSessionsByMac.size >= MAX_INBOUND_GATT_CLIENTS) flags = flags or MeshV2Policy.CAP_SLOTS_FULL
    return flags
  }

  private fun startL2capServer(btAdapter: BluetoothAdapter) {
    if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) {
      localL2capPsm = 0
      supportsL2capCoc = false
      return
    }
    if (l2capServerSocket != null) return
    try {
      val server = btAdapter.listenUsingInsecureL2capChannel()
      l2capServerSocket = server
      localL2capPsm = server.psm
      supportsL2capCoc = localL2capPsm > 0
      Log.i(TAG, "[L2CAP] Listening on insecure BLE L2CAP CoC PSM=$localL2capPsm")
      trace("V2_L2CAP_SERVER_STARTED", mapOf("PSM" to localL2capPsm))

      val thread = Thread({
        while (!resetting.get() && !destroyed.get()) {
          val socket = try {
            server.accept()
          } catch (e: IOException) {
            if (!resetting.get() && !destroyed.get()) {
              Log.w(TAG, "[L2CAP] accept ended: ${e.message}")
            }
            break
          }
          val addr = try { socket.remoteDevice?.address ?: "unknown" } catch (_: Throwable) { "unknown" }
          Log.i(TAG, "[L2CAP] Accepted inbound BLE L2CAP CoC from $addr")
          val link = StreamMeshLink(
            remoteAddress = addr,
            bearerRank = MeshV2Policy.BEARER_L2CAP,
            isOutbound = false,
            socket = socket,
            onFrameReceived = ::handleIncomingFrame,
            onClosed = ::handleLinkClosed,
          )
          registerAndStartLink(link)
        }
      }, "MeshV2L2capAccept").apply { isDaemon = true }
      l2capAcceptThread = thread
      thread.start()
    } catch (t: Throwable) {
      Log.w(TAG, "[L2CAP] Could not open L2CAP CoC server: ${t.message}")
      localL2capPsm = 0
      supportsL2capCoc = false
    }
  }

  private fun startRfcommServer(btAdapter: BluetoothAdapter) {
    if (rfcommServerSocket != null) return
    try {
      val server = btAdapter.listenUsingInsecureRfcommWithServiceRecord("MeshengerV2", RFCOMM_UUID)
      rfcommServerSocket = server
      supportsClassicEdr = true
      Log.i(TAG, "[RFCOMM] Listening on insecure Classic EDR RFCOMM uuid=$RFCOMM_UUID")
      trace("V2_RFCOMM_SERVER_STARTED", mapOf("UUID" to RFCOMM_UUID.toString()))

      val thread = Thread({
        while (!resetting.get() && !destroyed.get()) {
          val socket = try {
            server.accept()
          } catch (e: IOException) {
            if (!resetting.get() && !destroyed.get()) {
              Log.w(TAG, "[RFCOMM] accept ended: ${e.message}")
            }
            break
          }
          val addr = try { socket.remoteDevice?.address ?: "unknown" } catch (_: Throwable) { "unknown" }
          Log.i(TAG, "[RFCOMM] Accepted inbound Classic EDR RFCOMM from $addr")
          val link = StreamMeshLink(
            remoteAddress = addr,
            bearerRank = MeshV2Policy.BEARER_RFCOMM,
            isOutbound = false,
            socket = socket,
            onFrameReceived = ::handleIncomingFrame,
            onClosed = ::handleLinkClosed,
          )
          registerAndStartLink(link)
        }
      }, "MeshV2RfcommAccept").apply { isDaemon = true }
      rfcommAcceptThread = thread
      thread.start()
    } catch (t: Throwable) {
      Log.w(TAG, "[RFCOMM] Could not open Classic EDR RFCOMM server: ${t.message}")
      supportsClassicEdr = false
    }
  }

  /**
   * Probes only already-bonded Android phones (Major.PHONE) over insecure Classic EDR RFCOMM.
   * Audio peripherals, watches, speakers, and cars are strictly excluded.
   */
  fun probeBondedPhonesOverEdr() {
    if (!supportsClassicEdr || !started.get() || resetting.get()) return
    val btAdapter = adapter ?: return
    connectExecutor.execute {
      val bonded = try { btAdapter.bondedDevices.orEmpty() } catch (_: Throwable) { emptySet() }
      val now = SystemClock.elapsedRealtime()
      for (device in bonded) {
        if (resetting.get() || destroyed.get()) break
        val major = try { device.bluetoothClass?.majorDeviceClass } catch (_: Throwable) { null }
        if (major != BluetoothClass.Device.Major.PHONE) continue
        val addr = device.address?.uppercase() ?: continue
        val skipUntil = nonMeshBondedMacs[addr]
        if (skipUntil != null && now < skipUntil) continue
        if (linksById.values.any { it.bearerRank == MeshV2Policy.BEARER_RFCOMM && it.remoteAddress.equals(addr, ignoreCase = true) }) {
          continue
        }
        val key = "rfcomm:$addr"
        if (connectingPeers.putIfAbsent(key, now) != null) continue
        connectExecutor.execute {
          try {
            val socket = device.createInsecureRfcommSocketToServiceRecord(RFCOMM_UUID)
            socket.connect()
            Log.i(TAG, "[RFCOMM] Connected outbound Classic EDR RFCOMM to bonded phone $addr")
            val link = StreamMeshLink(
              remoteAddress = addr,
              bearerRank = MeshV2Policy.BEARER_RFCOMM,
              isOutbound = true,
              socket = socket,
              onFrameReceived = ::handleIncomingFrame,
              onClosed = ::handleLinkClosed,
            )
            registerAndStartLink(link)
          } catch (_: Throwable) {
            // Bonded phone is unreachable or not running Meshenger; don't re-probe for 5 min.
            nonMeshBondedMacs[addr] = SystemClock.elapsedRealtime() + 300_000L
          } finally {
            connectingPeers.remove(key)
          }
        }
      }
    }
  }

  private inner class GattServerSession(
    val device: BluetoothDevice,
    val macUpper: String,
  ) {
    @Volatile var mtu: Int = 23
    @Volatile var txPhy: Int = 1
    @Volatile var rxPhy: Int = 1
    @Volatile var link: GattMeshLink? = null
    @Volatile var closed: Boolean = false

    private val notifyCallLock = ReentrantLock()
    private val notifyWaitLock = Object()
    @Volatile private var notifyStatus: Int? = null
    private val rawNotifyCount = AtomicLong(0)
    private val rawNotifyWaitTotalUs = AtomicLong(0)
    private val rawNotifyMaxUs = AtomicLong(0)
    private val rawNotifyTimeouts = AtomicLong(0)

    fun onNotifyComplete(status: Int) {
      synchronized(notifyWaitLock) {
        notifyStatus = status
        notifyWaitLock.notifyAll()
      }
    }

    fun sendNotificationPacket(packet: ByteArray): Boolean {
      if (closed || resetting.get()) return false
      val server = gattServer ?: return false
      val notifyChar = server.getService(SERVICE_UUID)?.getCharacteristic(NOTIFY_CHAR_UUID) ?: return false

      notifyCallLock.lock()
      try {
        if (closed || resetting.get()) return false
        val startNs = System.nanoTime()
        synchronized(notifyWaitLock) { notifyStatus = null }
        val ok = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
          server.notifyCharacteristicChanged(device, notifyChar, false, packet) == BluetoothStatusCodes.SUCCESS
        } else {
          @Suppress("DEPRECATION")
          notifyChar.value = packet
          @Suppress("DEPRECATION")
          server.notifyCharacteristicChanged(device, notifyChar, false)
        }
        if (!ok) return false

        // Wait for controller HCI acceptance callback (normally 1-4ms; Android 9 bursts up to ~15ms).
        // Keeping waitCapMs=25ms on API <= 28 prevents firing overlapping notifications before
        // Android 9 finishes the previous one while remaining bounded if a callback is ever dropped.
        val waitCapMs = if (Build.VERSION.SDK_INT <= Build.VERSION_CODES.P) 25L else 60L
        val deadline = SystemClock.elapsedRealtime() + waitCapMs
        var timedOut = false
        val resultOk = synchronized(notifyWaitLock) {
          while (notifyStatus == null && !closed) {
            val rem = deadline - SystemClock.elapsedRealtime()
            if (rem <= 0L) {
              timedOut = true
              break
            }
            notifyWaitLock.wait(rem)
          }
          val status = notifyStatus
          status == null || status == BluetoothGatt.GATT_SUCCESS
        }
        val elapsedUs = (System.nanoTime() - startNs) / 1_000L
        rawNotifyCount.incrementAndGet()
        rawNotifyWaitTotalUs.addAndGet(elapsedUs)
        if (elapsedUs > rawNotifyMaxUs.get()) rawNotifyMaxUs.set(elapsedUs)
        if (timedOut) rawNotifyTimeouts.incrementAndGet()
        return resultOk
      } catch (_: Throwable) {
        return false
      } finally {
        notifyCallLock.unlock()
      }
    }

    fun ensureLinkStarted(): GattMeshLink {
      val existing = link
      if (existing != null && !closed && existing.isAlive()) return existing
      return resetLinkForFreshClient()
    }

    /**
     * Starts a fresh [GattMeshLink] at sequence 0 when a client (re-)enables CCCD notifications,
     * detaching any stale previous link without tearing down the live underlying BLE ACL.
     */
    fun resetLinkForFreshClient(): GattMeshLink {
      synchronized(this) {
        val stale = link
        link = null
        closed = false
        if (stale != null) {
          // Detach the old reliable channel cleanly without cancelling the active BLE ACL.
          stale.closeWithoutDisconnect("replaced_by_fresh_cccd")
        }
        val created = GattMeshLink(
          remoteAddress = device.address,
          isOutbound = false,
          initialMtu = mtu,
          sendRawPacket = ::sendNotificationPacket,
          onFrameReceived = ::handleIncomingFrame,
          onDisconnectTransport = {
            // Only tear down the ACL if this link is still the session's active link.
            if (link === null || link?.isAlive() == false) {
              closed = true
              try { gattServer?.cancelConnection(device) } catch (_: Throwable) {}
            }
          },
          onClosed = ::handleLinkClosed,
          rxWindowCredits = if (Build.VERSION.SDK_INT <= Build.VERSION_CODES.P) {
            GattReliableChannel.LEGACY_RX_CREDITS
          } else {
            GattReliableChannel.DEFAULT_RX_CREDITS
          },
          extraStats = {
            val cnt = rawNotifyCount.get()
            mapOf(
              "rawTxCount" to cnt,
              "rawTxAvgUs" to if (cnt > 0L) rawNotifyWaitTotalUs.get() / cnt else 0L,
              "rawTxMaxUs" to rawNotifyMaxUs.get(),
              "rawTxTimeouts" to rawNotifyTimeouts.get(),
            )
          },
        ).also {
          it.txPhy = txPhy
          it.rxPhy = rxPhy
        }
        link = created
        registerAndStartLink(created)
        return created
      }
    }

    fun updateMtu(newMtu: Int) {
      mtu = newMtu
      link?.updateMtu(newMtu)
    }

    fun updatePhy(tx: Int, rx: Int) {
      txPhy = tx
      rxPhy = rx
      link?.let {
        it.txPhy = tx
        it.rxPhy = rx
      }
    }

    fun markDisconnected(reason: String) {
      closed = true
      synchronized(notifyWaitLock) {
        notifyStatus = BluetoothGatt.GATT_FAILURE
        notifyWaitLock.notifyAll()
      }
      link?.close(reason)
    }
  }

  private fun startGattServerAndAdvertise(
    btAdapter: BluetoothAdapter,
    onReady: (Map<String, Any?>) -> Unit,
    onError: (String, String) -> Unit,
  ) {
    val completed = AtomicBoolean(false)
    var timeoutRunnable: Runnable? = null

    fun finish(status: Int) {
      mainHandler.post {
        if (!completed.compareAndSet(false, true)) return@post
        timeoutRunnable?.let(mainHandler::removeCallbacks)
        if (destroyed.get() || resetting.get()) return@post
        if (status != BluetoothGatt.GATT_SUCCESS) {
          gattServiceReady = false
          try { gattServer?.close() } catch (_: Throwable) {}
          gattServer = null
          onError("SERVICE_ADD_FAILED", "GATT service registration failed status=$status")
          return@post
        }
        gattServiceReady = true
        started.set(true)
        startAdvertising(btAdapter)
        probeBondedPhonesOverEdr()
        onReady(localCapabilitiesMap(btAdapter))
      }
    }

    val serverCallback = object : BluetoothGattServerCallback() {
      override fun onServiceAdded(status: Int, service: BluetoothGattService) {
        if (service.uuid == SERVICE_UUID) {
          finish(status)
        }
      }

      override fun onConnectionStateChange(device: BluetoothDevice, status: Int, newState: Int) {
        if (resetting.get() || !gattServiceReady) {
          if (newState == BluetoothProfile.STATE_CONNECTED) {
            try { gattServer?.cancelConnection(device) } catch (_: Throwable) {}
          }
          return
        }
        val macUpper = device.address.uppercase()
        if (newState == BluetoothProfile.STATE_CONNECTED) {
          if (serverSessionsByMac.containsKey(macUpper)) return
          if (serverSessionsByMac.size >= MAX_INBOUND_GATT_CLIENTS) {
            Log.w(TAG, "[SERVER] Rejecting $macUpper: inbound cap $MAX_INBOUND_GATT_CLIENTS reached")
            try { gattServer?.cancelConnection(device) } catch (_: Throwable) {}
            return
          }
          val session = GattServerSession(device, macUpper)
          serverSessionsByMac[macUpper] = session
          Log.d(TAG, "[SERVER] Client connected $macUpper (active=${serverSessionsByMac.size})")
          trace("V2_SERVER_CONNECTED", mapOf("MAC" to macUpper, "ACTIVE" to serverSessionsByMac.size))
          // Only request 2M PHY from the GATT server side when this connection is truly inbound
          // (avoid colliding with our own outbound client's setPreferredPhy LMP procedure).
          if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O && supports2mPhy && !outboundMacs.contains(macUpper)) {
            try {
              gattServer?.setPreferredPhy(
                device,
                BluetoothDevice.PHY_LE_2M_MASK,
                BluetoothDevice.PHY_LE_2M_MASK,
                BluetoothDevice.PHY_OPTION_NO_PREFERRED,
              )
            } catch (_: Throwable) {}
          }
        } else if (newState == BluetoothProfile.STATE_DISCONNECTED) {
          val session = serverSessionsByMac.remove(macUpper)
          if (session != null) {
            Log.d(TAG, "[SERVER] Client disconnected $macUpper status=$status (active=${serverSessionsByMac.size})")
            session.markDisconnected("gatt_server_disconnected_$status")
          }
        }
      }

      override fun onMtuChanged(device: BluetoothDevice, mtu: Int) {
        val macUpper = device.address.uppercase()
        serverSessionsByMac[macUpper]?.updateMtu(mtu)
        trace("V2_SERVER_MTU", mapOf("MAC" to macUpper, "MTU" to mtu))
      }

      override fun onPhyUpdate(device: BluetoothDevice, txPhy: Int, rxPhy: Int, status: Int) {
        val macUpper = device.address.uppercase()
        if (status == BluetoothGatt.GATT_SUCCESS) {
          serverSessionsByMac[macUpper]?.updatePhy(txPhy, rxPhy)
        }
        trace("V2_SERVER_PHY", mapOf("MAC" to macUpper, "TX_PHY" to txPhy, "RX_PHY" to rxPhy, "STATUS" to status))
      }

      override fun onDescriptorWriteRequest(
        device: BluetoothDevice,
        requestId: Int,
        descriptor: BluetoothGattDescriptor,
        preparedWrite: Boolean,
        responseNeeded: Boolean,
        offset: Int,
        value: ByteArray?,
      ) {
        val macUpper = device.address.uppercase()
        var session = serverSessionsByMac[macUpper]
        if (resetting.get() || !gattServiceReady) {
          if (responseNeeded) {
            try { gattServer?.sendResponse(device, requestId, BluetoothGatt.GATT_FAILURE, offset, value ?: ByteArray(0)) } catch (_: Throwable) {}
          }
          return
        }
        if (session == null) {
          if (serverSessionsByMac.size >= MAX_INBOUND_GATT_CLIENTS) {
            if (responseNeeded) {
              try { gattServer?.sendResponse(device, requestId, BluetoothGatt.GATT_FAILURE, offset, value ?: ByteArray(0)) } catch (_: Throwable) {}
            }
            return
          }
          session = GattServerSession(device, macUpper)
          serverSessionsByMac[macUpper] = session
        }
        if (responseNeeded) {
          try { gattServer?.sendResponse(device, requestId, BluetoothGatt.GATT_SUCCESS, offset, value ?: ByteArray(0)) } catch (_: Throwable) {}
        }
        if (descriptor.uuid == CCCD_UUID && value != null && value.isNotEmpty()) {
          val notifyEnabled = (value[0].toInt() and 0x03) != 0
          if (notifyEnabled) {
            session.resetLinkForFreshClient()
          }
        }
      }

      override fun onCharacteristicWriteRequest(
        device: BluetoothDevice,
        requestId: Int,
        characteristic: BluetoothGattCharacteristic,
        preparedWrite: Boolean,
        responseNeeded: Boolean,
        offset: Int,
        value: ByteArray?,
      ) {
        val macUpper = device.address.uppercase()
        val session = serverSessionsByMac[macUpper]
        if (responseNeeded) {
          val status = if (session != null && !resetting.get() && characteristic.uuid == WRITE_CHAR_UUID) {
            BluetoothGatt.GATT_SUCCESS
          } else {
            BluetoothGatt.GATT_FAILURE
          }
          try { gattServer?.sendResponse(device, requestId, status, offset, value ?: ByteArray(0)) } catch (_: Throwable) {}
        }
        if (session == null || resetting.get() || characteristic.uuid != WRITE_CHAR_UUID) return
        val bytes = value ?: return
        if (bytes.isEmpty()) return
        val link = session.link ?: session.ensureLinkStarted()
        link.onRawPacketReceived(bytes)
      }

      override fun onNotificationSent(device: BluetoothDevice, status: Int) {
        serverSessionsByMac[device.address.uppercase()]?.onNotifyComplete(status)
      }
    }

    val server = bluetoothManager.openGattServer(activity, serverCallback)
    if (server == null) {
      onError("SERVER_UNAVAILABLE", "openGattServer returned null")
      return
    }
    gattServer = server

    val writeChar = BluetoothGattCharacteristic(
      WRITE_CHAR_UUID,
      BluetoothGattCharacteristic.PROPERTY_WRITE_NO_RESPONSE or BluetoothGattCharacteristic.PROPERTY_WRITE,
      BluetoothGattCharacteristic.PERMISSION_WRITE,
    )
    val notifyChar = BluetoothGattCharacteristic(
      NOTIFY_CHAR_UUID,
      BluetoothGattCharacteristic.PROPERTY_NOTIFY,
      BluetoothGattCharacteristic.PERMISSION_READ,
    )
    notifyChar.addDescriptor(
      BluetoothGattDescriptor(
        CCCD_UUID,
        BluetoothGattDescriptor.PERMISSION_READ or BluetoothGattDescriptor.PERMISSION_WRITE,
      ),
    )
    val service = BluetoothGattService(SERVICE_UUID, BluetoothGattService.SERVICE_TYPE_PRIMARY)
    service.addCharacteristic(writeChar)
    service.addCharacteristic(notifyChar)

    if (!server.addService(service)) {
      try { server.close() } catch (_: Throwable) {}
      gattServer = null
      onError("SERVICE_ADD_FAILED", "addService returned false")
      return
    }

    timeoutRunnable = Runnable {
      if (completed.compareAndSet(false, true)) {
        gattServiceReady = false
        try { gattServer?.close() } catch (_: Throwable) {}
        gattServer = null
        onError("SERVICE_ADD_TIMEOUT", "Timed out waiting for GATT service registration")
      }
    }.also { mainHandler.postDelayed(it, 5_000L) }
  }

  private fun buildPrimaryAd(): AdvertiseData = AdvertiseData.Builder()
    .setIncludeTxPowerLevel(false)
    .setIncludeDeviceName(false)
    .addServiceUuid(ParcelUuid(SERVICE_UUID))
    .addManufacturerData(MeshV2Policy.TELEMETRY_MFG_ID, MeshV2Policy.buildPrimaryNodeTag(localNodeId))
    .build()

  private fun buildScanResponseAd(): AdvertiseData = AdvertiseData.Builder()
    .addManufacturerData(
      MeshV2Policy.MESH_MFG_ID,
      MeshV2Policy.buildScanResponsePayload(
        nodeId = localNodeId,
        dbHashBytes = currentDbHash,
        l2capPsm = localL2capPsm,
        caps = currentCapFlags(),
      ),
    )
    .build()

  private fun startAdvertising(btAdapter: BluetoothAdapter) {
    val adv = btAdapter.bluetoothLeAdvertiser
    if (adv == null) {
      Log.e(TAG, "[ADV] BluetoothLeAdvertiser unavailable")
      return
    }
    advertiser = adv
    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
      startLegacyModeAdvertisingSet(adv)
    } else {
      startLegacyAdvertiser(adv)
    }
  }

  @RequiresApi(Build.VERSION_CODES.O)
  private fun startLegacyModeAdvertisingSet(adv: BluetoothLeAdvertiser) {
    // Legacy connectable + scannable mode is universally connectable from Android 7 through Android 17
    // (eliminating Android 9 <-> Android 15/17 extended-advertising connect failures), while still
    // upgrading data connections to 2M PHY immediately after connect.
    val params = AdvertisingSetParameters.Builder()
      .setLegacyMode(true)
      .setConnectable(true)
      .setScannable(true)
      .setInterval(AdvertisingSetParameters.INTERVAL_LOW)
      .setTxPowerLevel(AdvertisingSetParameters.TX_POWER_HIGH)
      .build()

    val cb = object : AdvertisingSetCallback() {
      override fun onAdvertisingSetStarted(set: AdvertisingSet?, txPower: Int, status: Int) {
        if (status == ADVERTISE_SUCCESS) {
          advertisingSet = set
          Log.i(TAG, "[ADV] v2 AdvertisingSet started psm=$localL2capPsm txPower=$txPower")
        } else {
          Log.w(TAG, "[ADV] AdvertisingSet failed status=$status, falling back to legacy API")
          advertisingSet = null
          mainHandler.post { startLegacyAdvertiser(adv) }
        }
      }

      override fun onAdvertisingSetStopped(set: AdvertisingSet?) {
        if (advertisingSet === set) advertisingSet = null
      }
    }
    advertisingSetCallback = cb
    try {
      adv.startAdvertisingSet(params, buildPrimaryAd(), buildScanResponseAd(), null, null, cb)
    } catch (t: Throwable) {
      Log.w(TAG, "[ADV] startAdvertisingSet threw ${t.message}, falling back")
      startLegacyAdvertiser(adv)
    }
  }

  private fun startLegacyAdvertiser(adv: BluetoothLeAdvertiser) {
    val settings = AdvertiseSettings.Builder()
      .setAdvertiseMode(AdvertiseSettings.ADVERTISE_MODE_LOW_LATENCY)
      .setTxPowerLevel(AdvertiseSettings.ADVERTISE_TX_POWER_HIGH)
      .setConnectable(true)
      .build()
    legacyAdvertiseSettings = settings
    val cb = object : AdvertiseCallback() {
      override fun onStartSuccess(settingsInEffect: AdvertiseSettings) {
        Log.i(TAG, "[ADV] v2 legacy advertiser started")
      }
      override fun onStartFailure(errorCode: Int) {
        Log.e(TAG, "[ADV] v2 legacy advertiser failed errorCode=$errorCode")
      }
    }
    legacyAdvertiseCallback = cb
    try {
      adv.startAdvertising(settings, buildPrimaryAd(), buildScanResponseAd(), cb)
    } catch (t: Throwable) {
      Log.e(TAG, "[ADV] startAdvertising threw ${t.message}")
    }
  }

  fun updateAdvertiserHash(newHashBytes: ByteArray) {
    if (newHashBytes.isEmpty()) return
    currentDbHash = newHashBytes.copyOf()
    if (!started.get() || resetting.get()) return
    pendingAdvUpdateRunnable?.let(mainHandler::removeCallbacks)
    val task = Runnable {
      if (!started.get() || resetting.get()) return@Runnable
      val adv = advertiser ?: return@Runnable
      if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O && advertisingSet != null) {
        try {
          advertisingSet?.setScanResponseData(buildScanResponseAd())
        } catch (_: Throwable) {}
      } else {
        val cb = legacyAdvertiseCallback ?: return@Runnable
        val settings = legacyAdvertiseSettings ?: return@Runnable
        try { adv.stopAdvertising(cb) } catch (_: Throwable) {}
        try { adv.startAdvertising(settings, buildPrimaryAd(), buildScanResponseAd(), cb) } catch (_: Throwable) {}
      }
    }
    pendingAdvUpdateRunnable = task
    mainHandler.postDelayed(task, 250L)
  }

  /**
   * Initiates a persistent outbound link to a discovered BLE peer using the selected bearer
   * (`BEARER_L2CAP` on API 29+ pairs, or `BEARER_GATT` for Android 9 / fallback).
   */
  fun connectPeer(
    macAddress: String,
    peerNodeKeyHex: String,
    l2capPsm: Int,
    preferredBearerRank: Int,
  ): Boolean {
    if (!started.get() || resetting.get() || destroyed.get()) return false
    val macUpper = macAddress.uppercase()
    val peerKey = peerNodeKeyHex.ifEmpty { macUpper }

    // Skip if we already have an active link of equal or better rank to this peer key.
    val existing = linksById.values.firstOrNull {
      it.isAlive() && (
        (peerNodeKeyHex.isNotEmpty() && it.peerNodeKeyHex == peerNodeKeyHex) ||
          it.remoteAddress.equals(macUpper, ignoreCase = true)
        )
    }
    if (existing != null && existing.bearerRank >= preferredBearerRank) {
      return false
    }

    val now = SystemClock.elapsedRealtime()
    val prevAttempt = connectingPeers[peerKey]
    if (prevAttempt != null && now - prevAttempt < CONNECT_TIMEOUT_MS + 1000L) {
      return false
    }
    if (connectingPeers.putIfAbsent(peerKey, now) != null) return false

    val btAdapter = adapter
    if (btAdapter == null || !btAdapter.isEnabled) {
      connectingPeers.remove(peerKey)
      return false
    }

    val device = resolveBleDevice(btAdapter, macUpper)
    val l2capFailures = l2capFailureCounts[peerKey] ?: 0
    val useL2cap = preferredBearerRank == MeshV2Policy.BEARER_L2CAP &&
      supportsL2capCoc &&
      Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q &&
      l2capPsm in 0x0080..0x00FF &&
      l2capFailures < 2

    if (useL2cap) {
      connectExecutor.execute {
        connectViaL2cap(device, macUpper, peerKey, l2capPsm)
      }
    } else {
      connectExecutor.execute {
        connectViaGatt(device, macUpper, peerKey)
      }
    }
    return true
  }

  private fun resolveBleDevice(btAdapter: BluetoothAdapter, macUpper: String): BluetoothDevice {
    scannedDevicesByMac[macUpper]?.let { return it }
    return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
      btAdapter.getRemoteLeDevice(macUpper, BluetoothDevice.ADDRESS_TYPE_RANDOM)
    } else {
      @Suppress("DEPRECATION")
      btAdapter.getRemoteDevice(macUpper)
    }
  }

  @RequiresApi(Build.VERSION_CODES.Q)
  private fun connectViaL2cap(
    device: BluetoothDevice,
    macUpper: String,
    peerKey: String,
    psm: Int,
  ) {
    val startMs = SystemClock.elapsedRealtime()
    var permitHeld = false
    outboundMacs.add(macUpper)
    try {
      if (!leConnectInitiationSem.tryAcquire(3_000L, TimeUnit.MILLISECONDS)) {
        outboundMacs.remove(macUpper)
        connectingPeers.remove(peerKey)
        return
      }
      permitHeld = true
      if (resetting.get() || destroyed.get()) {
        outboundMacs.remove(macUpper)
        return
      }
      Log.i(TAG, "[L2CAP] Connecting BLE L2CAP CoC to $macUpper psm=$psm peerKey=$peerKey")
      val socket = device.createInsecureL2capChannel(psm)
      socket.connect()
      leConnectInitiationSem.release()
      permitHeld = false

      val connectMs = SystemClock.elapsedRealtime() - startMs
      l2capFailureCounts.remove(peerKey)
      Log.i(TAG, "[L2CAP] Connected $macUpper psm=$psm in ${connectMs}ms")
      trace("V2_L2CAP_CONNECTED", mapOf("MAC" to macUpper, "PSM" to psm, "CONNECT_MS" to connectMs))

      val link = StreamMeshLink(
        remoteAddress = macUpper,
        bearerRank = MeshV2Policy.BEARER_L2CAP,
        isOutbound = true,
        socket = socket,
        onFrameReceived = ::handleIncomingFrame,
        onClosed = { closedLink, reason ->
          outboundMacs.remove(macUpper)
          handleLinkClosed(closedLink, reason)
        },
      ).also {
        it.peerNodeKeyHex = peerKey
      }
      registerAndStartLink(link)

      // Boost the shared LE ACL link to CONNECTION_PRIORITY_HIGH (11.25-15ms, latency=0),
      // 2M PHY, and 251-byte DLE (triggered via MTU 517 exchange).
      attachL2capAclBooster(device, link)
    } catch (t: Throwable) {
      if (permitHeld) {
        leConnectInitiationSem.release()
      }
      outboundMacs.remove(macUpper)
      val failures = l2capFailureCounts.compute(peerKey) { _, v -> (v ?: 0) + 1 } ?: 1
      Log.w(TAG, "[L2CAP] Connect failed $macUpper psm=$psm (failures=$failures): ${t.message}")
      trace("V2_L2CAP_CONNECT_FAILED", mapOf("MAC" to macUpper, "PSM" to psm, "FAILURES" to failures, "ERROR" to t.message))
      emitOnMain(
        mapOf(
          "event" to "v2_connect_failed",
          "mac" to macUpper,
          "peerNodeKeyHex" to peerKey,
          "bearer" to "ble_l2cap",
          "error" to (t.message ?: "l2cap_connect_failed"),
        ),
      )
      // Immediately fall back to persistent 2M PHY GATT if L2CAP fails repeatedly.
      if (failures >= 2 && !resetting.get() && !destroyed.get()) {
        connectViaGatt(device, macUpper, peerKey)
        return
      }
    } finally {
      connectingPeers.remove(peerKey)
    }
  }

  /**
   * Opens a lightweight companion GATT handle on the same LE ACL link as an active L2CAP CoC
   * socket solely to request `CONNECTION_PRIORITY_HIGH` (11.25-15ms, latency=0), `2M PHY`, and
   * `MTU 517` (which triggers 251-byte BLE Data Length Extension on Android).
   * Re-asserts `CONNECTION_PRIORITY_HIGH` after Android unlocks initial connection params (~1s).
   */
  private fun attachL2capAclBooster(device: BluetoothDevice, link: StreamMeshLink) {
    if (!link.isAlive()) return
    mainHandler.post {
      if (!link.isAlive() || resetting.get() || destroyed.get()) return@post
      val cb = object : BluetoothGattCallback() {
        override fun onConnectionStateChange(g: BluetoothGatt, status: Int, newState: Int) {
          if (newState == BluetoothProfile.STATE_CONNECTED) {
            try { g.requestConnectionPriority(BluetoothGatt.CONNECTION_PRIORITY_HIGH) } catch (_: Throwable) {}
            try { g.requestMtu(517) } catch (_: Throwable) {}
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O && supports2mPhy) {
              try {
                g.setPreferredPhy(
                  BluetoothDevice.PHY_LE_2M_MASK,
                  BluetoothDevice.PHY_LE_2M_MASK,
                  BluetoothDevice.PHY_OPTION_NO_PREFERRED,
                )
              } catch (_: Throwable) {}
            }
            // Re-assert HIGH priority after Android's initial service-discovery conn-param lock expires.
            mainHandler.postDelayed({
              if (link.isAlive() && !resetting.get() && !destroyed.get()) {
                try { g.requestConnectionPriority(BluetoothGatt.CONNECTION_PRIORITY_HIGH) } catch (_: Throwable) {}
              }
            }, 1_100L)
          } else if (newState == BluetoothProfile.STATE_DISCONNECTED) {
            try { g.close() } catch (_: Throwable) {}
          }
        }

        override fun onPhyUpdate(g: BluetoothGatt, txPhy: Int, rxPhy: Int, status: Int) {
          if (status == BluetoothGatt.GATT_SUCCESS) {
            link.txPhy = txPhy
            link.rxPhy = rxPhy
            trace("V2_L2CAP_PHY_BOOST", mapOf("LINK_ID" to link.linkId, "TX_PHY" to txPhy, "RX_PHY" to rxPhy))
          }
        }
      }
      try {
        val gatt = device.connectGatt(activity, false, cb, BluetoothDevice.TRANSPORT_LE)
        if (link.isAlive()) {
          link.companionGatt = gatt
        } else {
          try { gatt?.close() } catch (_: Throwable) {}
        }
      } catch (_: Throwable) {}
    }
  }

  private fun connectViaGatt(
    device: BluetoothDevice,
    macUpper: String,
    peerKey: String,
  ) {
    val startMs = SystemClock.elapsedRealtime()
    outboundMacs.add(macUpper)
    val initPermitAcquired = try {
      leConnectInitiationSem.tryAcquire(3_000L, TimeUnit.MILLISECONDS)
    } catch (_: InterruptedException) {
      false
    }
    if (!initPermitAcquired) {
      outboundMacs.remove(macUpper)
      connectingPeers.remove(peerKey)
      return
    }
    Log.i(TAG, "[GATT-V2] Connecting persistent GATT to $macUpper peerKey=$peerKey")
    val initPermitReleased = AtomicBoolean(false)
    fun releaseInitPermit() {
      if (initPermitReleased.compareAndSet(false, true)) {
        leConnectInitiationSem.release()
      }
    }

    val setupDone = AtomicBoolean(false)
    val mtuAdvanced = AtomicBoolean(false)
    var mtuFallback: Runnable? = null
    var connectTimeout: Runnable? = null
    val gattRef = AtomicReference<BluetoothGatt?>(null)
    val linkRef = AtomicReference<GattMeshLink?>(null)
    val negotiatedMtu = AtomicInteger(23)
    val negotiatedTxPhy = AtomicInteger(1)
    val negotiatedRxPhy = AtomicInteger(1)

    val writeCallLock = ReentrantLock()
    val writeWaitLock = Object()
    val lastWriteStatus = AtomicReference<Int?>(null)
    val gattClosed = AtomicBoolean(false)
    val rawWriteCount = AtomicLong(0)
    val rawWriteWaitTotalUs = AtomicLong(0)
    val rawWriteMaxUs = AtomicLong(0)
    val rawWriteTimeouts = AtomicLong(0)
    val rawWriteBusyRetries = AtomicLong(0)

    fun failSetup(reason: String) {
      if (!setupDone.compareAndSet(false, true)) return
      connectTimeout?.let(mainHandler::removeCallbacks)
      mtuFallback?.let(mainHandler::removeCallbacks)
      releaseInitPermit()
      outboundMacs.remove(macUpper)
      connectingPeers.remove(peerKey)
      gattClosed.set(true)
      try { gattRef.get()?.disconnect() } catch (_: Throwable) {}
      try { gattRef.get()?.close() } catch (_: Throwable) {}
      Log.w(TAG, "[GATT-V2] Outbound setup failed $macUpper reason=$reason (${SystemClock.elapsedRealtime() - startMs}ms)")
      trace("V2_GATT_CONNECT_FAILED", mapOf("MAC" to macUpper, "REASON" to reason))
      emitOnMain(
        mapOf(
          "event" to "v2_connect_failed",
          "mac" to macUpper,
          "peerNodeKeyHex" to peerKey,
          "bearer" to "ble_gatt",
          "error" to reason,
        ),
      )
    }

    fun startDiscovery(g: BluetoothGatt) {
      if (!mtuAdvanced.compareAndSet(false, true)) return
      mtuFallback?.let(mainHandler::removeCallbacks)
      if (setupDone.get() || gattClosed.get()) return
      try {
        if (!g.discoverServices()) {
          failSetup("discover_services_not_started")
        }
      } catch (t: Throwable) {
        failSetup("discover_services_exception:${t.message}")
      }
    }

    val callback = object : BluetoothGattCallback() {
      override fun onConnectionStateChange(g: BluetoothGatt, status: Int, newState: Int) {
        if (newState == BluetoothProfile.STATE_CONNECTED) {
          releaseInitPermit()
          val connectMs = SystemClock.elapsedRealtime() - startMs
          trace("V2_GATT_CONNECTED", mapOf("MAC" to macUpper, "CONNECT_MS" to connectMs))
          try { g.requestConnectionPriority(BluetoothGatt.CONNECTION_PRIORITY_HIGH) } catch (_: Throwable) {}
          try {
            val mtuOk = g.requestMtu(517)
            if (mtuOk) {
              val fb = Runnable { startDiscovery(g) }
              mtuFallback = fb
              mainHandler.postDelayed(fb, 1_500L)
            } else {
              startDiscovery(g)
            }
          } catch (_: Throwable) {
            startDiscovery(g)
          }
        } else if (newState == BluetoothProfile.STATE_DISCONNECTED) {
          gattClosed.set(true)
          outboundMacs.remove(macUpper)
          synchronized(writeWaitLock) {
            lastWriteStatus.set(BluetoothGatt.GATT_FAILURE)
            writeWaitLock.notifyAll()
          }
          val activeLink = linkRef.get()
          if (activeLink != null) {
            activeLink.close("gatt_client_disconnected_$status")
            try { g.close() } catch (_: Throwable) {}
          } else {
            failSetup("disconnected_during_setup_status_$status")
          }
        }
      }

      override fun onMtuChanged(g: BluetoothGatt, mtu: Int, status: Int) {
        if (status == BluetoothGatt.GATT_SUCCESS) {
          negotiatedMtu.set(mtu)
          linkRef.get()?.updateMtu(mtu)
          trace("V2_GATT_MTU", mapOf("MAC" to macUpper, "MTU" to mtu))
        }
        startDiscovery(g)
      }

      override fun onPhyUpdate(g: BluetoothGatt, txPhy: Int, rxPhy: Int, status: Int) {
        if (status == BluetoothGatt.GATT_SUCCESS) {
          negotiatedTxPhy.set(txPhy)
          negotiatedRxPhy.set(rxPhy)
          linkRef.get()?.let {
            it.txPhy = txPhy
            it.rxPhy = rxPhy
          }
        }
        trace("V2_GATT_PHY", mapOf("MAC" to macUpper, "TX_PHY" to txPhy, "RX_PHY" to rxPhy, "STATUS" to status))
      }

      override fun onServicesDiscovered(g: BluetoothGatt, status: Int) {
        if (status != BluetoothGatt.GATT_SUCCESS) {
          failSetup("service_discovery_status_$status")
          return
        }
        val service = g.getService(SERVICE_UUID)
        val writeChar = service?.getCharacteristic(WRITE_CHAR_UUID)
        val notifyChar = service?.getCharacteristic(NOTIFY_CHAR_UUID)
        val cccd = notifyChar?.getDescriptor(CCCD_UUID)
        if (writeChar == null || notifyChar == null || cccd == null) {
          failSetup("mesh_characteristics_missing")
          return
        }
        if (!g.setCharacteristicNotification(notifyChar, true)) {
          failSetup("local_notify_enable_failed")
          return
        }
        val cccdVal = BluetoothGattDescriptor.ENABLE_NOTIFICATION_VALUE
        val cccdStarted = try {
          if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            g.writeDescriptor(cccd, cccdVal) == BluetoothStatusCodes.SUCCESS
          } else {
            @Suppress("DEPRECATION")
            cccd.value = cccdVal
            @Suppress("DEPRECATION")
            g.writeDescriptor(cccd)
          }
        } catch (_: Throwable) {
          false
        }
        if (!cccdStarted) {
          failSetup("cccd_write_not_started")
        }
      }

      override fun onDescriptorWrite(g: BluetoothGatt, descriptor: BluetoothGattDescriptor, status: Int) {
        if (descriptor.uuid != CCCD_UUID) return
        if (status != BluetoothGatt.GATT_SUCCESS) {
          failSetup("cccd_status_$status")
          return
        }
        if (!setupDone.compareAndSet(false, true)) return
        connectTimeout?.let(mainHandler::removeCallbacks)
        connectingPeers.remove(peerKey)

        // Upgrade active link to 2M PHY and re-assert CONNECTION_PRIORITY_HIGH now that
        // service discovery + CCCD are finished (Android's service-discovery conn-param lock
        // otherwise resets priority/latency right after discovery).
        try { g.requestConnectionPriority(BluetoothGatt.CONNECTION_PRIORITY_HIGH) } catch (_: Throwable) {}
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O && supports2mPhy) {
          try {
            g.setPreferredPhy(
              BluetoothDevice.PHY_LE_2M_MASK,
              BluetoothDevice.PHY_LE_2M_MASK,
              BluetoothDevice.PHY_OPTION_NO_PREFERRED,
            )
          } catch (_: Throwable) {}
        }
        mainHandler.postDelayed({
          if (!gattClosed.get() && !resetting.get() && !destroyed.get()) {
            try { g.requestConnectionPriority(BluetoothGatt.CONNECTION_PRIORITY_HIGH) } catch (_: Throwable) {}
          }
        }, 900L)

        val writeChar = g.getService(SERVICE_UUID)?.getCharacteristic(WRITE_CHAR_UUID)
        if (writeChar == null) {
          try { g.disconnect() } catch (_: Throwable) {}
          try { g.close() } catch (_: Throwable) {}
          return
        }
        writeChar.writeType = BluetoothGattCharacteristic.WRITE_TYPE_NO_RESPONSE

        val link = GattMeshLink(
          remoteAddress = macUpper,
          isOutbound = true,
          initialMtu = negotiatedMtu.get(),
          sendRawPacket = { packet ->
            if (gattClosed.get() || resetting.get()) {
              false
            } else {
              writeCallLock.lock()
              try {
                if (gattClosed.get() || resetting.get()) {
                  false
                } else {
                  val startNs = System.nanoTime()
                  var written = false
                  var timedOut = false
                  for (attempt in 0 until 4) {
                    synchronized(writeWaitLock) { lastWriteStatus.set(null) }
                    val rc = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                      g.writeCharacteristic(
                        writeChar,
                        packet,
                        BluetoothGattCharacteristic.WRITE_TYPE_NO_RESPONSE,
                      )
                    } else {
                      @Suppress("DEPRECATION")
                      writeChar.value = packet
                      @Suppress("DEPRECATION")
                      if (g.writeCharacteristic(writeChar)) BluetoothStatusCodes.SUCCESS else -1
                    }
                    if (rc == BluetoothStatusCodes.SUCCESS) {
                      // Wait for local HCI acceptance callback (~1-2ms for WRITE_TYPE_NO_RESPONSE).
                      val deadline = SystemClock.elapsedRealtime() + 50L
                      synchronized(writeWaitLock) {
                        while (lastWriteStatus.get() == null && !gattClosed.get()) {
                          val rem = deadline - SystemClock.elapsedRealtime()
                          if (rem <= 0L) {
                            timedOut = true
                            break
                          }
                          writeWaitLock.wait(rem)
                        }
                        val st = lastWriteStatus.get()
                        written = st == null || st == BluetoothGatt.GATT_SUCCESS
                      }
                      break
                    }
                    rawWriteBusyRetries.incrementAndGet()
                    // Transient GATT busy — pause 2ms and retry.
                    try { Thread.sleep(2L) } catch (_: InterruptedException) { break }
                  }
                  val elapsedUs = (System.nanoTime() - startNs) / 1_000L
                  rawWriteCount.incrementAndGet()
                  rawWriteWaitTotalUs.addAndGet(elapsedUs)
                  if (elapsedUs > rawWriteMaxUs.get()) rawWriteMaxUs.set(elapsedUs)
                  if (timedOut) rawWriteTimeouts.incrementAndGet()
                  written
                }
              } catch (_: Throwable) {
                false
              } finally {
                writeCallLock.unlock()
              }
            }
          },
          onFrameReceived = ::handleIncomingFrame,
          onDisconnectTransport = {
            gattClosed.set(true)
            outboundMacs.remove(macUpper)
            try { g.disconnect() } catch (_: Throwable) {}
            try { g.close() } catch (_: Throwable) {}
          },
          onClosed = ::handleLinkClosed,
          rxWindowCredits = if (Build.VERSION.SDK_INT <= Build.VERSION_CODES.P) {
            GattReliableChannel.LEGACY_RX_CREDITS
          } else {
            GattReliableChannel.DEFAULT_RX_CREDITS
          },
          extraStats = {
            val cnt = rawWriteCount.get()
            mapOf(
              "rawTxCount" to cnt,
              "rawTxAvgUs" to if (cnt > 0L) rawWriteWaitTotalUs.get() / cnt else 0L,
              "rawTxMaxUs" to rawWriteMaxUs.get(),
              "rawTxTimeouts" to rawWriteTimeouts.get(),
              "rawTxBusyRetries" to rawWriteBusyRetries.get(),
            )
          },
        ).also {
          it.peerNodeKeyHex = peerKey
          it.txPhy = negotiatedTxPhy.get()
          it.rxPhy = negotiatedRxPhy.get()
        }
        linkRef.set(link)
        Log.i(TAG, "[GATT-V2] Persistent link READY $macUpper mtu=${negotiatedMtu.get()} (${SystemClock.elapsedRealtime() - startMs}ms)")
        registerAndStartLink(link)
      }

      override fun onCharacteristicWrite(g: BluetoothGatt, characteristic: BluetoothGattCharacteristic, status: Int) {
        synchronized(writeWaitLock) {
          lastWriteStatus.set(status)
          writeWaitLock.notifyAll()
        }
      }

      override fun onCharacteristicChanged(g: BluetoothGatt, characteristic: BluetoothGattCharacteristic, value: ByteArray) {
        if (characteristic.uuid == NOTIFY_CHAR_UUID) {
          linkRef.get()?.onRawPacketReceived(value)
        }
      }

      @Suppress("DEPRECATION")
      override fun onCharacteristicChanged(g: BluetoothGatt, characteristic: BluetoothGattCharacteristic) {
        if (characteristic.uuid == NOTIFY_CHAR_UUID) {
          val value = characteristic.value ?: return
          linkRef.get()?.onRawPacketReceived(value)
        }
      }
    }

    connectTimeout = Runnable { failSetup("connect_timeout") }.also {
      mainHandler.postDelayed(it, CONNECT_TIMEOUT_MS)
    }

    mainHandler.post {
      if (resetting.get() || destroyed.get()) {
        failSetup("resetting")
        return@post
      }
      try {
        val opened = device.connectGatt(activity, false, callback, BluetoothDevice.TRANSPORT_LE)
        gattRef.set(opened)
        if (opened == null) {
          failSetup("connect_gatt_null")
        }
      } catch (t: Throwable) {
        failSetup("connect_gatt_exception:${t.message}")
      }
    }
  }

  private fun registerAndStartLink(link: MeshLink) {
    linksById[link.linkId] = link
    link.start()
    Log.d(TAG, "[BENCHMARK] TARGET_MAC:${link.remoteAddress} | EVENT:GATT_CONNECTED | TIMESTAMP:${System.currentTimeMillis()}")
    trace(
      "V2_LINK_UP",
      mapOf(
        "LINK_ID" to link.linkId,
        "MAC" to link.remoteAddress,
        "BEARER" to link.bearerName,
        "ROLE" to if (link.isOutbound) "outbound" else "inbound",
        "MTU" to link.mtu,
        "TX_PHY" to link.txPhy,
        "RX_PHY" to link.rxPhy,
      ),
    )
    emitOnMain(
      mapOf(
        "event" to "v2_link_up",
        "linkId" to link.linkId,
        "mac" to link.remoteAddress,
        "bearer" to link.bearerName,
        "bearerRank" to link.bearerRank,
        "isOutbound" to link.isOutbound,
        "mtu" to link.mtu,
        "txPhy" to link.txPhy,
        "rxPhy" to link.rxPhy,
      ),
    )
  }

  private fun handleLinkClosed(link: MeshLink, reason: String) {
    linksById.remove(link.linkId, link)
    val peerId = link.peerNodeId
    if (peerId != null) {
      linkByPeerNodeId.remove(peerId, link)
    }
    trace(
      "V2_LINK_DOWN",
      mapOf(
        "LINK_ID" to link.linkId,
        "PEER_NODE_ID" to peerId,
        "MAC" to link.remoteAddress,
        "BEARER" to link.bearerName,
        "REASON" to reason,
      ),
    )
    emitOnMain(
      mapOf(
        "event" to "v2_link_down",
        "linkId" to link.linkId,
        "peerNodeId" to (peerId ?: ""),
        "mac" to link.remoteAddress,
        "bearer" to link.bearerName,
        "reason" to reason,
      ),
    )
  }

  private fun handleIncomingFrame(link: MeshLink, payload: ByteArray) {
    if (payload.isEmpty()) return
    // Intercept native wire-level latency/bandwidth probes right in Kotlin (zero Dart overhead!).
    when (payload[0]) {
      BENCH_PING -> {
        if (payload.size >= 13) {
          val pong = payload.copyOf()
          pong[0] = BENCH_PONG
          link.sendFrame(pong, highPriority = true)
        }
        return
      }
      BENCH_PONG -> {
        if (payload.size >= 13) {
          val buf = ByteBuffer.wrap(payload, 1, 12).order(ByteOrder.BIG_ENDIAN)
          val seq = buf.int
          val sentNs = buf.long
          val rttUs = ((System.nanoTime() - sentNs) / 1_000L).coerceAtLeast(1L)
          pendingPingRttUs[seq] = rttUs
          pendingPings.remove(seq)?.countDown()
        }
        return
      }
      BENCH_BULK_DATA -> {
        if (payload.size >= 5) {
          val runId = ByteBuffer.wrap(payload, 1, 4).order(ByteOrder.BIG_ENDIAN).int
          val tracker = inboundBulkTrackers.computeIfAbsent(runId) { BulkRxTracker(firstAtNs = System.nanoTime()) }
          synchronized(tracker) {
            if (tracker.firstAtNs == 0L) tracker.firstAtNs = System.nanoTime()
            tracker.totalBytes += payload.size - 5
          }
        }
        return
      }
      BENCH_BULK_END -> {
        if (payload.size >= 9) {
          val buf = ByteBuffer.wrap(payload, 1, 8).order(ByteOrder.BIG_ENDIAN)
          val runId = buf.int
          val tracker = inboundBulkTrackers.remove(runId)
          val rxBytes = tracker?.totalBytes ?: 0
          val durUs = if (tracker != null && tracker.firstAtNs > 0L) {
            ((System.nanoTime() - tracker.firstAtNs) / 1_000L).coerceIn(1L, Int.MAX_VALUE.toLong()).toInt()
          } else {
            1
          }
          val ack = ByteArray(13)
          ack[0] = BENCH_BULK_ACK
          ByteBuffer.wrap(ack, 1, 12).order(ByteOrder.BIG_ENDIAN)
            .putInt(runId)
            .putInt(rxBytes)
            .putInt(durUs)
          link.sendFrame(ack, highPriority = true)
        }
        return
      }
      BENCH_BULK_ACK -> {
        if (payload.size >= 13) {
          val buf = ByteBuffer.wrap(payload, 1, 12).order(ByteOrder.BIG_ENDIAN)
          val runId = buf.int
          val rxBytes = buf.int
          val durUs = buf.int
          pendingBulkResults[runId] = rxBytes to durUs
          pendingBulkAcks.remove(runId)?.countDown()
        }
        return
      }
    }

    Log.d(TAG, "[BENCHMARK] TARGET_MAC:${link.remoteAddress} | EVENT:DELTA_RECEIVED | BYTES:${payload.size} | TIMESTAMP:${System.currentTimeMillis()}")
    emitOnMain(
      mapOf(
        "event" to "v2_frame",
        "linkId" to link.linkId,
        "peerNodeId" to (link.peerNodeId ?: ""),
        "mac" to link.remoteAddress,
        "bearer" to link.bearerName,
        "payload" to payload,
      ),
    )
  }

  /**
   * Binds a discovered [peerNodeId] to [linkId], deduplicating any inferior or crossed links.
   * Returns true if [linkId] was kept as the active link for [peerNodeId].
   */
  fun bindLinkPeer(linkId: String, peerNodeId: String): Boolean {
    val link = linksById[linkId] ?: return false
    if (!link.isAlive()) return false
    link.peerNodeId = peerNodeId
    link.peerNodeKeyHex = MeshV2Policy.nodeKeyHex(peerNodeId)

    val existing = linkByPeerNodeId[peerNodeId]
    if (existing == null || existing === link) {
      linkByPeerNodeId[peerNodeId] = link
      return true
    }

    val replace = MeshV2Policy.shouldReplaceExistingLink(
      localNodeId = localNodeId,
      remoteNodeId = peerNodeId,
      existingBearerRank = existing.bearerRank,
      existingIsOutbound = existing.isOutbound,
      candidateBearerRank = link.bearerRank,
      candidateIsOutbound = link.isOutbound,
      existingHealthy = existing.isAlive(),
    )
    return if (replace) {
      linkByPeerNodeId[peerNodeId] = link
      Log.i(TAG, "[LINK] Promoting ${link.bearerName}(${link.linkId}) over ${existing.bearerName}(${existing.linkId}) for peer=$peerNodeId")
      existing.close("superseded_by_${link.bearerName}_${link.linkId}")
      true
    } else {
      Log.i(TAG, "[LINK] Keeping ${existing.bearerName}(${existing.linkId}), closing duplicate ${link.bearerName}(${link.linkId}) for peer=$peerNodeId")
      link.close("duplicate_link_lost_tiebreak")
      false
    }
  }

  fun sendFrame(
    linkId: String?,
    peerNodeId: String?,
    payload: ByteArray,
    highPriority: Boolean,
  ): Boolean {
    val target = when {
      !linkId.isNullOrEmpty() -> linksById[linkId]
      !peerNodeId.isNullOrEmpty() -> linkByPeerNodeId[peerNodeId]
      else -> null
    } ?: return false
    if (!target.isAlive()) return false
    val ok = target.sendFrame(payload, highPriority)
    if (ok) {
      Log.d(TAG, "[BENCHMARK] TARGET_MAC:${target.remoteAddress} | EVENT:OFFER_SENT | TIMESTAMP:${System.currentTimeMillis()}")
    }
    return ok
  }

  /**
   * Parallel hardware fan-out: enqueues [payload] simultaneously onto every active bound link
   * (except [excludePeerIds]) in a single MethodChannel call.
   */
  fun broadcastFrame(
    payload: ByteArray,
    excludePeerIds: Set<String>,
    highPriority: Boolean,
  ): List<String> {
    val sentPeers = ArrayList<String>()
    for ((peerId, link) in linkByPeerNodeId) {
      if (excludePeerIds.contains(peerId)) continue
      if (!link.isAlive()) continue
      if (link.sendFrame(payload, highPriority)) {
        sentPeers.add(peerId)
        Log.d(TAG, "[BENCHMARK] TARGET_MAC:${link.remoteAddress} | EVENT:OFFER_SENT | TIMESTAMP:${System.currentTimeMillis()}")
      }
    }
    return sentPeers
  }

  fun getTransportStats(): Map<String, Any?> {
    val links = linksById.values.map { it.statsMap() }
    return mapOf(
      "localNodeId" to localNodeId,
      "localNodeKeyHex" to localNodeKeyHex,
      "l2capPsm" to localL2capPsm,
      "supports2mPhy" to supports2mPhy,
      "supportsL2capCoc" to supportsL2capCoc,
      "supportsClassicEdr" to supportsClassicEdr,
      "activeLinkCount" to links.size,
      "boundPeerCount" to linkByPeerNodeId.size,
      "links" to links,
    )
  }

  /**
   * Runs a pure native wire-layer RTT + sustained bulk throughput benchmark over a live peer link.
   */
  fun runLinkBenchmark(
    peerNodeId: String,
    pingCount: Int,
    bulkBytes: Int,
    onDone: (Map<String, Any?>) -> Unit,
  ) {
    connectExecutor.execute {
      val link = linkByPeerNodeId[peerNodeId]
        ?: linksById.values.firstOrNull { it.isAlive() }
      if (link == null || !link.isAlive()) {
        mainHandler.post {
          onDone(mapOf("ok" to false, "error" to "no_active_link_for_peer"))
        }
        return@execute
      }

      // 1. Measure wire ping-pong RTT (ms).
      val rttSamplesMs = ArrayList<Double>()
      val safePings = pingCount.coerceIn(0, 100)
      for (i in 0 until safePings) {
        val seq = benchSeqGen.incrementAndGet()
        val latch = CountDownLatch(1)
        pendingPings[seq] = latch
        val pkt = ByteArray(13)
        pkt[0] = BENCH_PING
        ByteBuffer.wrap(pkt, 1, 12).order(ByteOrder.BIG_ENDIAN)
          .putInt(seq)
          .putLong(System.nanoTime())
        if (!link.sendFrame(pkt, highPriority = true)) {
          pendingPings.remove(seq)
          break
        }
        if (latch.await(2_000L, TimeUnit.MILLISECONDS)) {
          pendingPingRttUs.remove(seq)?.let { rttUs ->
            rttSamplesMs.add(rttUs / 1000.0)
          }
        } else {
          pendingPings.remove(seq)
          pendingPingRttUs.remove(seq)
        }
      }
      rttSamplesMs.sort()

      // 2. Measure sustained bulk wire bandwidth (KB/s).
      var txKbPerSec = 0.0
      var rxKbPerSec = 0.0
      var totalElapsedMs = 0.0
      var rxBytesConfirmed = 0
      val safeBulk = bulkBytes.coerceIn(0, 2 * 1024 * 1024)
      if (safeBulk > 0) {
        val runId = benchSeqGen.incrementAndGet()
        val ackLatch = CountDownLatch(1)
        pendingBulkAcks[runId] = ackLatch
        val chunkPayloadSize = 16_384
        val startNs = System.nanoTime()
        var remaining = safeBulk
        while (remaining > 0 && link.isAlive()) {
          val n = minOf(chunkPayloadSize, remaining)
          val frame = ByteArray(5 + n)
          frame[0] = BENCH_BULK_DATA
          ByteBuffer.wrap(frame, 1, 4).order(ByteOrder.BIG_ENDIAN).putInt(runId)
          // Fill deterministic non-zero bytes.
          for (j in 0 until n) frame[5 + j] = (j and 0xFF).toByte()
          if (!link.sendFrame(frame, highPriority = false)) break
          remaining -= n
        }
        val endFrame = ByteArray(9)
        endFrame[0] = BENCH_BULK_END
        ByteBuffer.wrap(endFrame, 1, 8).order(ByteOrder.BIG_ENDIAN)
          .putInt(runId)
          .putInt(safeBulk)
        link.sendFrame(endFrame, highPriority = false)

        if (ackLatch.await(30_000L, TimeUnit.MILLISECONDS)) {
          totalElapsedMs = (System.nanoTime() - startNs) / 1_000_000.0
          val res = pendingBulkResults.remove(runId)
          rxBytesConfirmed = res?.first ?: 0
          val rxDurMs = (res?.second ?: 1) / 1000.0
          if (totalElapsedMs > 0.0) {
            txKbPerSec = (rxBytesConfirmed / 1024.0) / (totalElapsedMs / 1000.0)
          }
          if (rxDurMs > 0.0) {
            rxKbPerSec = (rxBytesConfirmed / 1024.0) / (rxDurMs / 1000.0)
          }
        } else {
          pendingBulkAcks.remove(runId)
          pendingBulkResults.remove(runId)
        }
      }

      val report = mapOf(
        "ok" to true,
        "peerNodeId" to (link.peerNodeId ?: peerNodeId),
        "bearer" to link.bearerName,
        "role" to if (link.isOutbound) "outbound" else "inbound",
        "txPhy" to link.txPhy,
        "rxPhy" to link.rxPhy,
        "mtu" to link.mtu,
        "pingSamples" to rttSamplesMs.size,
        "rttMinMs" to (rttSamplesMs.firstOrNull() ?: 0.0),
        "rttP50Ms" to if (rttSamplesMs.isNotEmpty()) rttSamplesMs[rttSamplesMs.size / 2] else 0.0,
        "rttMeanMs" to if (rttSamplesMs.isNotEmpty()) rttSamplesMs.average() else 0.0,
        "rttMaxMs" to (rttSamplesMs.lastOrNull() ?: 0.0),
        "bulkRequestedBytes" to safeBulk,
        "bulkConfirmedBytes" to rxBytesConfirmed,
        "bulkTotalElapsedMs" to totalElapsedMs,
        "bulkEndToEndKbPerSec" to txKbPerSec,
        "bulkReceiverKbPerSec" to rxKbPerSec,
      )
      mainHandler.post { onDone(report) }
    }
  }

  fun resetTransport(onDone: (() -> Unit)? = null) {
    resetting.set(true)
    started.set(false)
    gattServiceReady = false
    pendingAdvUpdateRunnable?.let(mainHandler::removeCallbacks)
    pendingAdvUpdateRunnable = null

    // Close all active links cleanly.
    for (link in linksById.values.toList()) {
      try { link.close("transport_reset") } catch (_: Throwable) {}
    }
    linksById.clear()
    linkByPeerNodeId.clear()
    for (session in serverSessionsByMac.values.toList()) {
      try { session.markDisconnected("transport_reset") } catch (_: Throwable) {}
    }
    serverSessionsByMac.clear()
    connectingPeers.clear()
    outboundMacs.clear()
    l2capFailureCounts.clear()

    // Stop advertising.
    try {
      if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
        advertisingSetCallback?.let { cb ->
          try { advertiser?.stopAdvertisingSet(cb) } catch (_: Throwable) {}
        }
        advertisingSetCallback = null
        advertisingSet = null
      }
      legacyAdvertiseCallback?.let { cb ->
        try { advertiser?.stopAdvertising(cb) } catch (_: Throwable) {}
      }
      legacyAdvertiseCallback = null
    } catch (_: Throwable) {}

    // Close L2CAP, RFCOMM, and GATT servers.
    try { l2capServerSocket?.close() } catch (_: Throwable) {}
    l2capServerSocket = null
    localL2capPsm = 0
    try { rfcommServerSocket?.close() } catch (_: Throwable) {}
    rfcommServerSocket = null
    try { gattServer?.close() } catch (_: Throwable) {}
    gattServer = null

    emitOnMain(mapOf("event" to "v2_transport_reset"))
    if (onDone != null) {
      // Short settling window so Android releases the old GATT serverIf cleanly.
      mainHandler.postDelayed({
        resetting.set(false)
        onDone()
      }, 250L)
    } else {
      resetting.set(false)
    }
  }

  fun destroy() {
    destroyed.set(true)
    resetTransport(null)
    mainHandler.removeCallbacksAndMessages(null)
  }
}
