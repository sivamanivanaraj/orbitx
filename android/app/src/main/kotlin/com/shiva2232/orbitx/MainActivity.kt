package com.sivamaniv.aran

import android.app.KeyguardManager
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.net.VpnService
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.util.Log
import android.view.View
import android.view.WindowInsets
import android.view.WindowInsetsController
import android.widget.Toast
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import io.flutter.embedding.engine.dart.DartExecutor
import kotlinx.coroutines.MainScope

import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import frpwrapper.Frpwrapper
import android.os.Looper
import android.os.PowerManager
import android.provider.Settings
import kotlin.concurrent.thread
import kotlinx.coroutines.cancel
import android.view.WindowManager

import io.flutter.plugin.common.EventChannel

class MainActivity : FlutterActivity() {
    private val scope = MainScope()
    private lateinit var methodChannel: MethodChannel
    private var pendingPermissionResult: MethodChannel.Result? = null
    private var pendingVpnArgs: Map<*, *>? = null
    @Volatile private var logcatEventSink: EventChannel.EventSink? = null
    @Volatile private var logcatProcess: Process? = null
    private var logcatThread: Thread? = null
    private val logcatHandler = Handler(Looper.getMainLooper())
    private var ttsEventSink: EventChannel.EventSink? = null
    private var ttsController: AndroidTtsController? = null
    private var deviceLockEventSink: EventChannel.EventSink? = null
    private var deviceLockReceiver: BroadcastReceiver? = null
    private var installedAppsBridge: InstalledAppsBridge? = null

    private val tunReadyReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context?, intent: Intent?) {
            methodChannel.invokeMethod("tunReady", null)
        }
    }

    private val connectionReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context?, intent: Intent?) {
            val peerIp = intent?.getStringExtra("peerIp")
            val peerPort = intent?.getIntExtra("peerPort", 0) ?: 0
            methodChannel.invokeMethod(
                "connectionEstablished",
                mapOf("peerIp" to peerIp, "peerPort" to peerPort),
            )
            showTunnelConnectedToast()
        }
    }

    private val connectionLostReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context?, intent: Intent?) {
            methodChannel.invokeMethod("connectionLost", null)
        }
    }

    private val startFailedReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context?, intent: Intent?) {
            methodChannel.invokeMethod(
                "vpnStartFailed",
                mapOf("code" to intent?.getIntExtra("code", -1)),
            )
        }
    }

    private lateinit var connectivityManager: ConnectivityManager

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)

        // Initialize FRP Native with a writable directory for TOML configs
        try {
            Frpwrapper.init(cacheDir.absolutePath)
        } catch (e: Exception) {
            Log.e("MainActivity", "Failed to initialize FRP Native: ${e.message}")
        }

        // lockscreen activity
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O_MR1) {
            setShowWhenLocked(true)
            setTurnScreenOn(true)
        } else {
            @Suppress("DEPRECATION")
            window.addFlags(
                WindowManager.LayoutParams.FLAG_SHOW_WHEN_LOCKED or
                WindowManager.LayoutParams.FLAG_TURN_SCREEN_ON or
                WindowManager.LayoutParams.FLAG_DISMISS_KEYGUARD
            )
        }

        
        handleLockscreenIntent(intent)
        // above lock screen activity
        connectivityManager = getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager

        val filter1 = IntentFilter(TUN_READY_ACTION)
        val filter2 = IntentFilter(CONNECTION_ESTABLISHED_ACTION)
        val filter3 = IntentFilter(CONNECTION_LOST_ACTION)
        val filter4 = IntentFilter(VPN_START_FAILED_ACTION)

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            registerReceiver(tunReadyReceiver, filter1, RECEIVER_NOT_EXPORTED)
            registerReceiver(connectionReceiver, filter2, RECEIVER_NOT_EXPORTED)
            registerReceiver(connectionLostReceiver, filter3, RECEIVER_NOT_EXPORTED)
            registerReceiver(startFailedReceiver, filter4, RECEIVER_NOT_EXPORTED)
        } else {
            registerReceiver(tunReadyReceiver, filter1)
            registerReceiver(connectionReceiver, filter2)
            registerReceiver(connectionLostReceiver, filter3)
            registerReceiver(startFailedReceiver, filter4)
        }
    }

    override fun onResume() {
        super.onResume()
        stopService(Intent(this, AranPacketService::class.java))
        hideNavigationBar()
    }

    override fun onStart() {
        super.onStart()
        isVisible = true
        AranActivityLaunchSignal.activityStarted()
        AranActivityOverlay.dismiss(this)
    }

    override fun onStop() {
        isVisible = false
        super.onStop()
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (hasFocus) {
            hideNavigationBar()
        }
    }

    private fun hideNavigationBar() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            window.insetsController?.let { controller ->
                controller.systemBarsBehavior =
                    WindowInsetsController.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
                controller.hide(WindowInsets.Type.navigationBars())
            }
        } else {
            @Suppress("DEPRECATION")
            window.decorView.systemUiVisibility =
                View.SYSTEM_UI_FLAG_HIDE_NAVIGATION or
                View.SYSTEM_UI_FLAG_IMMERSIVE_STICKY
        }
    }

        // This triggers when the app is already open/running in the background
    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        handleLockscreenIntent(intent)
        
        // Tell Flutter to navigate to the new initial route if the engine is already warm
        if (intent.getBooleanExtra("launched_from_lockscreen", false)) {
            flutterEngine?.navigationChannel?.pushRoute("/lockscreen")
        }
    }

    private fun handleLockscreenIntent(intent: Intent?) {
        if (intent?.getBooleanExtra("launched_from_lockscreen", false) == true) {
            intent.putExtra("route", "/lockscreen")
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        installedAppsBridge = InstalledAppsBridge(this).also {
            it.attachTo(flutterEngine.dartExecutor.binaryMessenger)
        }
        ttsController = AndroidTtsController(applicationContext) { event ->
            ttsEventSink?.success(event)
        }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, TTS_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "speak" -> {
                        val text = call.argument<String>("text")
                        val utteranceId = call.argument<String>("utteranceId")
                        if (text.isNullOrBlank() || utteranceId.isNullOrBlank()) {
                            result.error(
                                "INVALID_TTS_REQUEST",
                                "Text and utterance ID are required.",
                                null,
                            )
                        } else {
                            ttsController?.speak(text, utteranceId)
                            result.success(null)
                        }
                    }
                    "stop" -> {
                        ttsController?.stop()
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, AranOverlayConfig.CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "getSettings" -> result.success(
                        mapOf(
                            "canDrawOverlays" to canDrawOverlays(),
                            "launchMode" to AranOverlayConfig.launchMode(this),
                        ),
                    )
                    "requestPermission" -> {
                        if (canDrawOverlays()) {
                            result.success(true)
                        } else {
                            try {
                                startActivity(
                                    Intent(
                                        Settings.ACTION_MANAGE_OVERLAY_PERMISSION,
                                        Uri.fromParts("package", packageName, null),
                                    ),
                                )
                                result.success(false)
                            } catch (error: Exception) {
                                result.error(
                                    "OVERLAY_SETTINGS_UNAVAILABLE",
                                    error.message ?: "Could not open overlay permission settings.",
                                    null,
                                )
                            }
                        }
                    }
                    "setLaunchMode" -> {
                        val mode = call.argument<String>("mode")
                        if (mode != AranOverlayConfig.MODE_PROMPT &&
                            mode != AranOverlayConfig.MODE_AUTOMATIC
                        ) {
                            result.error("INVALID_MODE", "Unsupported overlay launch mode.", null)
                        } else {
                            getSharedPreferences(AranOverlayConfig.PREFERENCES, MODE_PRIVATE)
                                .edit()
                                .putString(AranOverlayConfig.MODE_KEY, mode)
                                .apply()
                            result.success(true)
                        }
                    }
                    else -> result.notImplemented()
                }
            }
        EventChannel(flutterEngine.dartExecutor.binaryMessenger, TTS_EVENT_CHANNEL)
            .setStreamHandler(
                object : EventChannel.StreamHandler {
                    override fun onListen(
                        arguments: Any?,
                        events: EventChannel.EventSink,
                    ) {
                        ttsEventSink = events
                    }

                    override fun onCancel(arguments: Any?) {
                        ttsEventSink = null
                    }
                },
            )
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, COBRA_API_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "connect" -> startCobraApiSession(result)
                    else -> result.notImplemented()
                }
            }
        methodChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL)
        EventChannel(flutterEngine.dartExecutor.binaryMessenger, LOG_CHANNEL)
            .setStreamHandler(
                object : EventChannel.StreamHandler {
                    override fun onListen(arguments: Any?, events: EventChannel.EventSink) {
                        startLogcatCapture(events)
                    }

                    override fun onCancel(arguments: Any?) {
                        stopLogcatCapture()
                    }
                },
            )
        EventChannel(flutterEngine.dartExecutor.binaryMessenger, DEVICE_LOCK_CHANNEL)
            .setStreamHandler(
                object : EventChannel.StreamHandler {
                    override fun onListen(arguments: Any?, events: EventChannel.EventSink) {
                        deviceLockEventSink = events
                        registerDeviceLockReceiver()
                    }

                    override fun onCancel(arguments: Any?) {
                        deviceLockEventSink = null
                        unregisterDeviceLockReceiver()
                    }
                },
            )
        methodChannel.setMethodCallHandler { call, result ->
            when (call.method) {
                "requestPermission" -> {
                    if (pendingPermissionResult != null) {
                        result.error("ALREADY_PENDING", "VPN permission request already in progress", null)
                        return@setMethodCallHandler
                    }
                    val prepare = VpnService.prepare(this)
                    if (prepare != null) {
                        pendingPermissionResult = result
                        pendingVpnArgs = call.arguments as? Map<*, *>
                        startActivityForResult(prepare, 1002)
                    } else {
                        startHomeService(call.arguments as? Map<*, *>)
                        result.success(true)
                    }
                }
                "stopService" -> {
                    thread(name = "orbitx-vpn-stop") {
                        val stopCode = try {
                            VpnBridge.stopEngine()
                        } catch (t: Throwable) {
                            Log.e("MainActivity", "Failed to stop native VPN engine", t)
                            -1
                        }
                        runOnUiThread {
                            if (stopCode == 0) {
                                stopService(Intent(this, HomeVpnService::class.java))
                                result.success(true)
                            } else {
                                result.error("STOP_FAILED", "Native VPN stop failed (code $stopCode)", null)
                            }
                        }
                    }
                }
                "startFrps" -> {
                    val config = call.argument<String>("config")
                    if (config != null) {
                        runFrpOperation(result, "startFrps") {
                            Frpwrapper.startFrps(config)
                            "FRPS Starting"
                        }
                    } else result.error("ARG_ERR", "Config missing", null)
                }
                "stopFrps" -> {
                    runFrpOperation(result, "stopFrps") {
                        Frpwrapper.stopFrps()
                        "FRPS Stopped"
                    }
                }
                "startFrpc" -> {
                    val config = call.argument<String>("config")
                    if (config != null) {
                        runFrpOperation(result, "startFrpc") {
                            Frpwrapper.startFrpc(config)
                            "FRPC Starting"
                        }
                    } else result.error("ARG_ERR", "Config missing", null)
                }
                "stopFrpc" -> {
                    runFrpOperation(result, "stopFrpc") {
                        Frpwrapper.stopFrpc()
                        "FRPC Stopped"
                    }
                }
                "isFrpsRunning" ->
                    runFrpOperation(result, "isFrpsRunning") { Frpwrapper.isFrpsRunning() }
                "isFrpcRunning" ->
                    runFrpOperation(result, "isFrpcRunning") { Frpwrapper.isFrpcRunning() }
                "checkPort" -> {
                    val port = call.argument<Int>("port") ?: 0
                    runFrpOperation(result, "checkPort") { Frpwrapper.checkPort(port) }
                }
                else -> result.notImplemented()
            }
        }
    }

    override fun onDestroy() {
        ttsEventSink = null
        ttsController?.dispose()
        ttsController = null
        deviceLockEventSink = null
        unregisterDeviceLockReceiver()
        installedAppsBridge?.dispose()
        installedAppsBridge = null
        super.onDestroy()
        stopLogcatCapture()
        scope.cancel()
        try { unregisterReceiver(tunReadyReceiver) } catch (e: Exception) {}
        try { unregisterReceiver(connectionReceiver) } catch (e: Exception) {}
        try { unregisterReceiver(connectionLostReceiver) } catch (e: Exception) {}
        try { unregisterReceiver(startFailedReceiver) } catch (e: Exception) {}
    }

    private fun startCobraApiSession(result: MethodChannel.Result) {
        CobraApiSessionConnector(this).request(
            onSuccess = { port, token ->
                result.success(mapOf("port" to port, "token" to token))
            },
            onError = { code, message ->
                result.error(code, message, null)
            },
        )
    }

    private fun canDrawOverlays(): Boolean =
        Build.VERSION.SDK_INT < Build.VERSION_CODES.M || Settings.canDrawOverlays(this)

    private fun showTunnelConnectedToast() {
        Toast.makeText(this, "Connected over tunnel", Toast.LENGTH_SHORT).show()
    }

    private fun registerDeviceLockReceiver() {
        if (deviceLockReceiver != null) return

        val receiver = object : BroadcastReceiver() {
            override fun onReceive(context: Context?, intent: Intent?) {
                val event = when (intent?.action) {
                    Intent.ACTION_SCREEN_ON -> "SCREEN_ON"
                    Intent.ACTION_SCREEN_OFF -> "SCREEN_OFF"
                    Intent.ACTION_USER_PRESENT -> "UNLOCKED"
                    else -> return
                }
                val keyguard = getSystemService(Context.KEYGUARD_SERVICE) as KeyguardManager
                val power = getSystemService(Context.POWER_SERVICE) as PowerManager

                deviceLockEventSink?.success(
                    mapOf(
                        "event" to event,
                        "isLocked" to keyguard.isKeyguardLocked,
                        "isInteractive" to power.isInteractive,
                    ),
                )
            }
        }
        val filter = IntentFilter().apply {
            addAction(Intent.ACTION_SCREEN_ON)
            addAction(Intent.ACTION_SCREEN_OFF)
            addAction(Intent.ACTION_USER_PRESENT)
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            registerReceiver(receiver, filter, Context.RECEIVER_NOT_EXPORTED)
        } else {
            registerReceiver(receiver, filter)
        }
        deviceLockReceiver = receiver
    }

    private fun unregisterDeviceLockReceiver() {
        deviceLockReceiver?.let {
            unregisterReceiver(it)
            deviceLockReceiver = null
        }
    }

    private fun startLogcatCapture(sink: EventChannel.EventSink) {
        stopLogcatCapture()
        logcatEventSink = sink
        val command = mutableListOf("logcat", "-v", "time")
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
            command.add("--pid=${android.os.Process.myPid()}")
        } else {
            command.addAll(listOf("-s", "Go:V", "HomeVpnService:V", "MainActivity:V"))
        }
        val process = try {
            ProcessBuilder(command).redirectErrorStream(true).start()
        } catch (e: Exception) {
            logcatEventSink = null
            sink.error("LOGCAT_START_FAILED", e.message, null)
            return
        }
        logcatProcess = process
        logcatThread = thread(name = "orbitx-logcat-reader", isDaemon = true) {
            try {
                process.inputStream.bufferedReader().useLines { lines ->
                    lines.forEach { line ->
                        if (!Thread.currentThread().isInterrupted) {
                            logcatHandler.post {
                                if (logcatEventSink === sink) {
                                    sink.success(line)
                                }
                            }
                        }
                    }
                }
                val exitCode = process.waitFor()
                if (!Thread.currentThread().isInterrupted && logcatEventSink === sink) {
                    logcatHandler.post {
                        if (logcatEventSink === sink) {
                            sink.error("LOGCAT_EXITED", "logcat exited ($exitCode)", null)
                        }
                    }
                }
            } catch (e: InterruptedException) {
                Thread.currentThread().interrupt()
            } catch (e: Exception) {
                if (!Thread.currentThread().isInterrupted && logcatEventSink === sink) {
                    logcatHandler.post {
                        if (logcatEventSink === sink) {
                            sink.error("LOGCAT_READ_FAILED", e.message, null)
                        }
                    }
                }
            }
        }
    }

    private fun stopLogcatCapture() {
        logcatEventSink = null
        val process = logcatProcess
        logcatProcess = null
        process?.destroy()
        logcatThread?.interrupt()
        logcatThread = null
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == 1002) {
            if (resultCode == RESULT_OK) {
                startHomeService(pendingVpnArgs)
                pendingPermissionResult?.success(true)
            } else {
                pendingPermissionResult?.success(false)
            }
            pendingPermissionResult = null
            pendingVpnArgs = null
        }
    }

    private fun startHomeService(args: Map<*, *>?) {
        val intent = Intent(this, HomeVpnService::class.java).apply {
            action = "START_VPN"
            putExtra("pairingHash", args?.get("pairingHash") as? String)
            putExtra("role", args?.get("role") as? String)
            putExtra("deviceName", args?.get("deviceName") as? String)
            putExtra("presharedSecret", args?.get("presharedSecret") as? String)
            putExtra("internetMode", args?.get("internetMode") as? Boolean ?: false)
            putExtra("internetGateway", false)
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            startForegroundService(intent)
        } else {
            startService(intent)
        }
    }

    private fun runFrpOperation(
        result: MethodChannel.Result,
        operationName: String,
        operation: () -> Any?,
    ) {
        thread(name = "orbitx-$operationName") {
            try {
                val value = operation()
                runOnUiThread { result.success(value) }
            } catch (error: Exception) {
                reportFrpOperationFailure(result, operationName, error)
            } catch (error: LinkageError) {
                reportFrpOperationFailure(result, operationName, error)
            }
        }
    }

    private fun reportFrpOperationFailure(
        result: MethodChannel.Result,
        operationName: String,
        error: Throwable,
    ) {
        Log.e("MainActivity", "FRP $operationName failed", error)
        runOnUiThread {
            result.error(
                "FRP_OPERATION_FAILED",
                "FRP $operationName failed: ${error.message ?: "native error"}",
                null,
            )
        }
    }

    companion object {
        @Volatile
        var isVisible = false
            private set

        private const val COBRA_API_CHANNEL = "orbitx/cobra_api"

        private const val CHANNEL = "com.home.vpn/permission"
        private const val TTS_CHANNEL = "orbitx/tts"
        private const val TTS_EVENT_CHANNEL = "orbitx/tts_events"
        private const val LOG_CHANNEL = "com.home.vpn/logs"
        private const val DEVICE_LOCK_CHANNEL = "device_lock/events"
        private const val TUN_READY_ACTION = "com.sivamaniv.aran.TUN_READY"
        private const val CONNECTION_ESTABLISHED_ACTION = "com.sivamaniv.aran.CONNECTION_ESTABLISHED"
        private const val CONNECTION_LOST_ACTION = "com.sivamaniv.aran.CONNECTION_LOST"
        private const val VPN_START_FAILED_ACTION = "com.sivamaniv.aran.VPN_START_FAILED"
    }
}
