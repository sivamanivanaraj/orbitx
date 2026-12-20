package com.sivamaniv.aran

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.Service
import android.content.Intent
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.util.Log
import frpwrapper.Frpwrapper
import io.flutter.FlutterInjector
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.Executors

class AranPacketService : Service() {
    private var flutterEngine: FlutterEngine? = null
    private var ttsController: AndroidTtsController? = null
    private var ttsEventSink: EventChannel.EventSink? = null
    private var cobraApiChannel: MethodChannel? = null
    private var ttsMethodChannel: MethodChannel? = null
    private var ttsEventChannel: EventChannel? = null
    private var backgroundChannel: MethodChannel? = null
    private var androidNativeChannel: MethodChannel? = null
    private var installedAppsBridge: InstalledAppsBridge? = null
    @Volatile
    private var frpInitialized = false
    private val operationExecutor = Executors.newSingleThreadExecutor()
    private val mainHandler = Handler(Looper.getMainLooper())

    override fun onCreate() {
        super.onCreate()
        startForeground(NOTIFICATION_ID, buildNotification())
        startHeadlessFlutterEngine()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        startForeground(NOTIFICATION_ID, buildNotification())
        return START_NOT_STICKY
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onDestroy() {
        ttsEventSink = null
        ttsController?.dispose()
        ttsController = null
        installedAppsBridge?.dispose()
        installedAppsBridge = null
        cobraApiChannel?.setMethodCallHandler(null)
        ttsMethodChannel?.setMethodCallHandler(null)
        ttsEventChannel?.setStreamHandler(null)
        backgroundChannel?.setMethodCallHandler(null)
        androidNativeChannel?.setMethodCallHandler(null)
        operationExecutor.shutdownNow()
        flutterEngine?.destroy()
        flutterEngine = null
        super.onDestroy()
    }

    private fun startHeadlessFlutterEngine() {
        try {
            val loader = FlutterInjector.instance().flutterLoader()
            loader.startInitialization(applicationContext)
            loader.ensureInitializationComplete(applicationContext, null)

            val engine = FlutterEngine(applicationContext)
            flutterEngine = engine
            installMethodChannels(engine)
            engine.dartExecutor.executeDartEntrypoint(
                DartExecutor.DartEntrypoint(
                    loader.findAppBundlePath(),
                    "aranBackgroundMain",
                ),
            )
        } catch (error: Exception) {
            Log.e(TAG, "Could not start Aran's background packet runtime.", error)
            stopSelf()
        }
    }

    private fun installMethodChannels(engine: FlutterEngine) {
        val messenger = engine.dartExecutor.binaryMessenger
        installedAppsBridge = InstalledAppsBridge(this).also { it.attachTo(messenger) }
        ttsController = AndroidTtsController(applicationContext) { event ->
            ttsEventSink?.success(event)
        }

        cobraApiChannel = MethodChannel(messenger, COBRA_API_CHANNEL).also { channel ->
            channel.setMethodCallHandler { call, result ->
                if (call.method != "connect") {
                    result.notImplemented()
                } else {
                    CobraApiSessionConnector(this).request(
                        onSuccess = { port, token ->
                            result.success(mapOf("port" to port, "token" to token))
                        },
                        onError = { code, message ->
                            result.error(code, message, null)
                        },
                    )
                }
            }
        }

        ttsMethodChannel = MethodChannel(messenger, TTS_CHANNEL).also { channel ->
            channel.setMethodCallHandler { call, result ->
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
        }

        ttsEventChannel = EventChannel(messenger, TTS_EVENT_CHANNEL).also { channel ->
            channel.setStreamHandler(
                object : EventChannel.StreamHandler {
                    override fun onListen(arguments: Any?, events: EventChannel.EventSink) {
                        ttsEventSink = events
                    }

                    override fun onCancel(arguments: Any?) {
                        ttsEventSink = null
                    }
                },
            )
        }

        backgroundChannel = MethodChannel(messenger, BACKGROUND_CHANNEL).also { channel ->
            channel.setMethodCallHandler { call, result ->
                if (call.method == "stop") {
                    result.success(null)
                    stopSelf()
                } else {
                    result.notImplemented()
                }
            }
        }

        androidNativeChannel = MethodChannel(messenger, ANDROID_NATIVE_CHANNEL).also { channel ->
            channel.setMethodCallHandler(::handleAndroidNativeCall)
        }
    }

    private fun handleAndroidNativeCall(
        call: io.flutter.plugin.common.MethodCall,
        result: MethodChannel.Result,
    ) {
        when (call.method) {
            "requestPermission" ->
                result.error(
                    "UI_REQUIRED",
                    "VPN permission must be granted while Aran is visible.",
                    null,
                )
            "stopService" -> runNativeOperation(result, "stopService") {
                val stopCode = VpnBridge.stopEngine()
                if (stopCode != 0) {
                    error("Native VPN stop failed (code $stopCode).")
                }
                stopService(Intent(this, HomeVpnService::class.java))
                true
            }
            "startFrps" -> {
                val config = call.argument<String>("config")
                if (config == null) {
                    result.error("ARG_ERR", "Config missing", null)
                } else {
                    runFrpOperation(result, "startFrps") {
                        Frpwrapper.startFrps(config)
                        "FRPS Starting"
                    }
                }
            }
            "stopFrps" -> runFrpOperation(result, "stopFrps") {
                Frpwrapper.stopFrps()
                "FRPS Stopped"
            }
            "startFrpc" -> {
                val config = call.argument<String>("config")
                if (config == null) {
                    result.error("ARG_ERR", "Config missing", null)
                } else {
                    runFrpOperation(result, "startFrpc") {
                        Frpwrapper.startFrpc(config)
                        "FRPC Starting"
                    }
                }
            }
            "stopFrpc" -> runFrpOperation(result, "stopFrpc") {
                Frpwrapper.stopFrpc()
                "FRPC Stopped"
            }
            "isFrpsRunning" ->
                runFrpOperation(result, "isFrpsRunning") { Frpwrapper.isFrpsRunning() }
            "isFrpcRunning" ->
                runFrpOperation(result, "isFrpcRunning") { Frpwrapper.isFrpcRunning() }
            "checkPort" -> {
                val port = call.argument<Int>("port") ?: 0
                runFrpOperation(result, "checkPort") { Frpwrapper.checkPort(port) }
            }
            "addAllowedApp", "removeAllowedApp" ->
                result.error(
                    "UNSUPPORTED_OPERATION",
                    "${call.method} is not implemented by Aran.",
                    null,
                )
            else -> result.notImplemented()
        }
    }

    private fun runNativeOperation(
        result: MethodChannel.Result,
        name: String,
        operation: () -> Any?,
    ) {
        operationExecutor.execute {
            try {
                val value = operation()
                mainHandler.post { result.success(value) }
            } catch (error: Exception) {
                reportOperationFailure(result, name, error)
            } catch (error: LinkageError) {
                reportOperationFailure(result, name, error)
            }
        }
    }

    private fun runFrpOperation(
        result: MethodChannel.Result,
        name: String,
        operation: () -> Any?,
    ) {
        runNativeOperation(result, name) {
            if (!frpInitialized) {
                synchronized(this) {
                    if (!frpInitialized) {
                        Frpwrapper.init(cacheDir.absolutePath)
                        frpInitialized = true
                    }
                }
            }
            operation()
        }
    }

    private fun reportOperationFailure(
        result: MethodChannel.Result,
        name: String,
        error: Throwable,
    ) {
        Log.e(TAG, "Aran background operation $name failed.", error)
        mainHandler.post {
            result.error(
                "BACKGROUND_OPERATION_FAILED",
                "Aran background operation $name failed: ${error.message ?: "native error"}",
                null,
            )
        }
    }

    private fun buildNotification(): Notification {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val manager = getSystemService(NotificationManager::class.java)
            manager.createNotificationChannel(
                NotificationChannel(
                    NOTIFICATION_CHANNEL,
                    "Aran packet processing",
                    NotificationManager.IMPORTANCE_LOW,
                ),
            )
        }
        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(this, NOTIFICATION_CHANNEL)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(this)
        }
        return builder
            .setContentTitle("Aran is processing a request")
            .setContentText("Handling a request received by Cobra API")
            .setSmallIcon(android.R.drawable.stat_notify_sync)
            .setOngoing(true)
            .build()
    }

    private companion object {
        const val TAG = "AranPacketService"
        const val NOTIFICATION_CHANNEL = "aran_packet_processing"
        const val NOTIFICATION_ID = 8132
        const val COBRA_API_CHANNEL = "orbitx/cobra_api"
        const val TTS_CHANNEL = "orbitx/tts"
        const val TTS_EVENT_CHANNEL = "orbitx/tts_events"
        const val BACKGROUND_CHANNEL = "orbitx/background"
        const val ANDROID_NATIVE_CHANNEL = "com.home.vpn/permission"
    }
}
