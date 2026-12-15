package com.bregger.edison.meshenger

import android.Manifest
import android.annotation.SuppressLint
import android.bluetooth.BluetoothAdapter
import android.content.Intent
import android.content.pm.ApplicationInfo
import android.content.pm.PackageManager
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.util.Log
import androidx.core.app.ActivityCompat
import com.bregger.edison.meshenger.v2.MeshTransportManager
import com.bregger.edison.meshenger.v2.MeshV2Policy
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
  private val TAG = "NativeMeshService"

  private var eventSink: EventChannel.EventSink? = null
  private var bleRadio: NativeBleRadio? = null
  private var transportManager: MeshTransportManager? = null

  override fun onCreate(savedInstanceState: Bundle?) {
    super.onCreate(savedInstanceState)
    if ((applicationInfo.flags and ApplicationInfo.FLAG_DEBUGGABLE) != 0) {
      window.addFlags(android.view.WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
      Log.i(TAG, "[DEV] keepScreenOn=true")
    }
  }

  override fun onDestroy() {
    eventSink = null
    transportManager?.destroy()
    transportManager = null
    stopService(Intent(this, MeshForegroundService::class.java))
    bleRadio?.close()
    bleRadio = null
    super.onDestroy()
  }

  override fun onPause() {
    super.onPause()
    Log.d(TAG, "[DIAGNOSTIC] APP_STATE:BACKGROUND")
  }

  override fun onResume() {
    super.onResume()
    Log.d(TAG, "[DIAGNOSTIC] APP_STATE:FOREGROUND")
  }

  override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
    super.configureFlutterEngine(flutterEngine)

    transportManager?.destroy()
    val transport = MeshTransportManager(this) { payload ->
      eventSink?.success(payload)
    }
    transportManager = transport

    bleRadio?.close()
    val radio = NativeBleRadio(
      activity = this,
      serviceUuid = MeshTransportManager.SERVICE_UUID,
      onDeviceScanned = { device -> transport.cacheScannedDevice(device) },
    )
    bleRadio = radio
    EventChannel(flutterEngine.dartExecutor.binaryMessenger, "com.featherfawks.mesh/radio_events")
      .setStreamHandler(radio)

    val identityStorage = MeshIdentityStorage(applicationContext)
    MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "com.bregger.edison.meshenger/identity")
      .setMethodCallHandler { call, result ->
        try {
          when (call.method) {
            "read_seed" -> result.success(identityStorage.readSeed())
            "write_seed" -> {
              identityStorage.writeSeed(call.argument<String>("seed") ?: error("Missing identity seed"))
              result.success(null)
            }
            else -> result.notImplemented()
          }
        } catch (_: Exception) {
          result.error("IDENTITY_STORAGE", "Could not access this phone's protected identity", null)
        }
      }

    val methodChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "com.featherfawks.mesh/ble")
    val eventChannel = EventChannel(flutterEngine.dartExecutor.binaryMessenger, "com.featherfawks.mesh/ble_events")

    eventChannel.setStreamHandler(object : EventChannel.StreamHandler {
      override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
        eventSink = events
        MeshForegroundServiceEvents.setEventSink(events)
      }

      override fun onCancel(arguments: Any?) {
        eventSink = null
        MeshForegroundServiceEvents.setEventSink(null)
      }
    })

    methodChannel.setMethodCallHandler { call, result ->
      when (call.method) {
        "adapter_state" -> result.success(radio.adapterState())
        "start_scan" -> {
          val balanced = call.argument<Boolean>("balanced") ?: false
          radio.startScan(result, balanced = balanced)
        }
        "stop_scan" -> {
          radio.stopScan()
          result.success(null)
        }
        "request_bluetooth_enable" -> radio.requestEnable(result)
        "start_mesh_foreground_service" -> startMeshForegroundService(result)
        "stop_mesh_foreground_service" -> {
          stopService(Intent(this, MeshForegroundService::class.java))
          result.success(null)
        }
        "set_mesh_foreground_service_active" -> {
          val active = call.argument<Boolean>("active") ?: true
          result.success(MeshForegroundService.setMeshRadioActive(active))
        }
        "get_debug_wake_lock_state" -> {
          val isDebuggable = (applicationInfo.flags and ApplicationInfo.FLAG_DEBUGGABLE) != 0
          result.success(isDebuggable && MeshForegroundService.isDebugWakeLockHeld())
        }
        "set_debug_wake_lock" -> {
          if ((applicationInfo.flags and ApplicationInfo.FLAG_DEBUGGABLE) == 0) {
            result.error("DEBUG_ONLY", "The test wake lock is only available in debug builds", null)
          } else {
            val enabled = call.argument<Boolean>("enabled") == true
            result.success(MeshForegroundService.setDebugWakeLockEnabled(enabled))
          }
        }
        "force_toggle_bluetooth" -> forceToggleBluetooth(result)

        // --- V2 Pure-Bluetooth Transport API ---
        "v2_start_transport" -> {
          val nodeId = call.argument<String>("nodeId") ?: ""
          val hashBytes = coercePayloadBytes(call.argument<Any?>("hash")) ?: ByteArray(8)
          transport.startTransport(
            nodeId = nodeId,
            dbHashBytes = hashBytes,
            onReady = { info -> result.success(info) },
            onError = { code, message -> result.error(code, message, null) },
          )
        }
        "v2_reset_transport" -> {
          transport.resetTransport { result.success(null) }
        }
        "v2_update_hash" -> {
          val hashBytes = coercePayloadBytes(call.argument<Any?>("hash")) ?: ByteArray(8)
          transport.updateAdvertiserHash(hashBytes)
          result.success(null)
        }
        "v2_connect_peer" -> {
          val mac = call.argument<String>("macAddress") ?: ""
          val peerNodeKeyHex = call.argument<String>("peerNodeKeyHex") ?: ""
          val l2capPsm = call.argument<Number>("l2capPsm")?.toInt() ?: 0
          val bearerRank = call.argument<Number>("bearerRank")?.toInt() ?: MeshV2Policy.BEARER_GATT
          val started = transport.connectPeer(
            macAddress = mac,
            peerNodeKeyHex = peerNodeKeyHex,
            l2capPsm = l2capPsm,
            preferredBearerRank = bearerRank,
          )
          result.success(started)
        }
        "v2_bind_peer" -> {
          val linkId = call.argument<String>("linkId") ?: ""
          val peerNodeId = call.argument<String>("peerNodeId") ?: ""
          result.success(transport.bindLinkPeer(linkId, peerNodeId))
        }
        "v2_disconnect_peer" -> {
          val linkId = call.argument<String>("linkId")
          val peerNodeId = call.argument<String>("peerNodeId")
          val reason = call.argument<String>("reason") ?: "topology_reconfig"
          result.success(transport.disconnectPeer(linkId, peerNodeId, reason))
        }
        "v2_send_frame" -> {
          val linkId = call.argument<String>("linkId")
          val peerNodeId = call.argument<String>("peerNodeId")
          val payload = coercePayloadBytes(call.argument<Any?>("payload"))
          val highPriority = call.argument<Boolean>("highPriority") ?: false
          if (payload == null) {
            result.error("BAD_ARGS", "payload is required", null)
          } else {
            result.success(transport.sendFrame(linkId, peerNodeId, payload, highPriority))
          }
        }
        "v2_broadcast_frame" -> {
          val payload = coercePayloadBytes(call.argument<Any?>("payload"))
          val exclude = (call.argument<List<*>>("excludePeerIds") ?: emptyList<Any?>())
            .mapNotNull { it as? String }
            .toSet()
          val highPriority = call.argument<Boolean>("highPriority") ?: true
          if (payload == null) {
            result.error("BAD_ARGS", "payload is required", null)
          } else {
            result.success(transport.broadcastFrame(payload, exclude, highPriority))
          }
        }
        "v2_transport_stats" -> {
          result.success(transport.getTransportStats())
        }
        "v2_bench_link" -> {
          val peerNodeId = call.argument<String>("peerNodeId") ?: ""
          val pingCount = call.argument<Number>("pingCount")?.toInt() ?: 20
          val bulkBytes = call.argument<Number>("bulkBytes")?.toInt() ?: (128 * 1024)
          transport.runLinkBenchmark(
            peerNodeId = peerNodeId,
            pingCount = pingCount,
            bulkBytes = bulkBytes,
            onDone = { report -> result.success(report) },
          )
        }
        "reset_server" -> {
          transport.resetTransport { result.success(null) }
        }
        else -> result.notImplemented()
      }
    }
  }

  private fun startMeshForegroundService(result: MethodChannel.Result) {
    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S && arrayOf(
        Manifest.permission.BLUETOOTH_SCAN,
        Manifest.permission.BLUETOOTH_CONNECT,
        Manifest.permission.BLUETOOTH_ADVERTISE,
      ).any { ActivityCompat.checkSelfPermission(this, it) != PackageManager.PERMISSION_GRANTED }
    ) {
      result.error("BLUETOOTH_PERMISSION_REQUIRED", "Allow Nearby Devices before starting the mesh", null)
      return
    }
    if (MeshForegroundService.isRunning()) {
      MeshForegroundService.setMeshRadioActive(true)
      result.success(true)
      return
    }
    val serviceIntent = Intent(this, MeshForegroundService::class.java)
      .setAction(MeshForegroundService.ACTION_START)
    try {
      if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
        startForegroundService(serviceIntent)
      } else {
        startService(serviceIntent)
      }
      result.success(true)
    } catch (error: Exception) {
      Log.e(TAG, "Failed to start mesh foreground service", error)
      result.error(
        "FOREGROUND_SERVICE_START_FAILED",
        error.message ?: "Android could not start the mesh foreground service",
        null,
      )
    }
  }

  @SuppressLint("MissingPermission")
  private fun forceToggleBluetooth(result: MethodChannel.Result) {
    val adapter = BluetoothAdapter.getDefaultAdapter() ?: run {
      result.error("no_adapter", "Bluetooth adapter not available", null)
      return
    }
    if (Build.VERSION.SDK_INT >= 31) {
      result.success(false)
      return
    }
    try {
      @Suppress("DEPRECATION")
      adapter.disable()
      Handler(Looper.getMainLooper()).postDelayed({
        @Suppress("DEPRECATION")
        adapter.enable()
        result.success(true)
      }, 2000L)
    } catch (t: Throwable) {
      result.error("reset_failed", t.message, null)
    }
  }

  private fun coercePayloadBytes(payloadAny: Any?): ByteArray? = when (payloadAny) {
    is ByteArray -> payloadAny
    is List<*> -> try {
      val list = payloadAny.filterNotNull().map { (it as Number).toInt() and 0xFF }
      ByteArray(list.size) { idx -> list[idx].toByte() }
    } catch (_: Throwable) {
      null
    }
    else -> null
  }
}
