package com.sivamaniv.aran

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.Service
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Bitmap
import android.graphics.Canvas
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.provider.Settings
import android.util.Base64
import android.util.Log
import frpwrapper.Frpwrapper
import java.io.Closeable
import java.net.InetAddress
import java.net.Socket
import java.util.Locale
import java.util.concurrent.Executors
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import org.json.JSONObject

class AranPacketService : Service() {
    private val mainHandler = Handler(Looper.getMainLooper())
    private val operationExecutor = Executors.newSingleThreadExecutor()
    private val pendingUtterances = linkedMapOf<String, String>()
    private val stopping = AtomicBoolean(false)
    @Volatile private var client: AranGipClient? = null
    @Volatile private var connecting = false
    @Volatile private var frpInitialized = false
    @Volatile private var inboxDrained = false
    @Volatile private var nextRetryMs = INITIAL_RETRY_MS
    @Volatile private var launchDecisionLatch: CountDownLatch? = null
    private var ttsController: AndroidTtsController? = null

    override fun onCreate() {
        super.onCreate()
        startForeground(NOTIFICATION_ID, buildNotification("Waiting for Cobra API"))
        ttsController = AndroidTtsController(applicationContext, ::onTtsEvent)
        connectToCobraApi()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        startForeground(NOTIFICATION_ID, buildNotification("Handling a Cobra API request"))
        if (client == null) connectToCobraApi()
        return START_NOT_STICKY
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onDestroy() {
        stopping.set(true)
        mainHandler.removeCallbacksAndMessages(null)
        launchDecisionLatch?.countDown()
        AranActivityOverlay.dismiss(this)
        client?.close()
        client = null
        pendingUtterances.clear()
        ttsController?.dispose()
        ttsController = null
        operationExecutor.shutdownNow()
        super.onDestroy()
    }

    private fun connectToCobraApi() {
        if (stopping.get() || client != null || connecting) return
        connecting = true
        CobraApiSessionConnector(this).request(
            onSuccess = { port, token ->
                if (stopping.get()) {
                    connecting = false
                    return@request
                }
                Thread({
                    try {
                        val socket = Socket()
                        socket.connect(
                            java.net.InetSocketAddress(InetAddress.getByName("127.0.0.1"), port),
                            CONNECT_TIMEOUT_MS,
                        )
                        socket.tcpNoDelay = true
                        val connection = AranGipClient(socket)
                        client = connection
                        connection.hello(token)
                        nextRetryMs = INITIAL_RETRY_MS
                        while (!stopping.get() && !connection.isClosed) {
                            handlePacket(connection, connection.read())
                        }
                    } catch (error: Exception) {
                        if (!stopping.get()) Log.w(TAG, "Cobra API connection ended.", error)
                    } finally {
                        client?.close()
                        client = null
                        connecting = false
                        if (!stopping.get()) {
                            if (MainActivity.isVisible) {
                                stopSelf()
                            } else if (!inboxDrained) {
                                scheduleReconnect()
                            } else {
                                maybeStopWhenDrained()
                            }
                        }
                    }
                }, "AranPacketReceiver").apply {
                    isDaemon = true
                    start()
                }
            },
            onError = { code, message ->
                connecting = false
                if (!stopping.get()) {
                    Log.w(TAG, "$code: $message")
                    scheduleReconnect()
                }
            },
        )
    }

    private fun scheduleReconnect() {
        val delay = nextRetryMs
        nextRetryMs = (nextRetryMs * 2).coerceAtMost(MAX_RETRY_MS)
        mainHandler.postDelayed({
            if (stopping.get()) return@postDelayed
            if (MainActivity.isVisible) {
                stopSelf()
            } else if (client == null) {
                connectToCobraApi()
            }
        }, delay)
    }

    private fun handlePacket(connection: AranGipClient, packet: AranGipPacket) {
        if (
            packet.type in setOf(MSG_TTS_REQUEST, MSG_COMMAND, MSG_CALL) &&
            shouldHandOffToActivity(connection, packet)
        ) {
            return
        }
        when (packet.type) {
            MSG_TTS_REQUEST -> handleTtsRequest(connection, packet)
            MSG_COMMAND -> handleCommand(connection, packet)
            MSG_SYSTEM_EVENT -> {
                val event = JSONObject(String(packet.data, Charsets.UTF_8)).optString("event")
                if (event == "inbox_drained") {
                    mainHandler.post {
                        inboxDrained = true
                        maybeStopWhenDrained()
                    }
                }
            }
            MSG_ERROR -> Log.w(TAG, "Cobra API returned an error: ${String(packet.data, Charsets.UTF_8)}")
            else -> Log.w(TAG, "Ignoring unsupported GIP message ${packet.type}.")
        }
    }

    private fun shouldHandOffToActivity(
        connection: AranGipClient,
        packet: AranGipPacket,
    ): Boolean {
        if (packet.type == MSG_CALL && !isIncomingCallOffer(packet)) return false
        if (MainActivity.isVisible) {
            handOffToActivity(connection)
            return true
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M && !Settings.canDrawOverlays(this)) {
            return false
        }

        if (packet.type == MSG_CALL) {
            val opened = promptForIncomingCall(connection, packet)
            if (opened) handOffToActivity(connection)
            return opened
        }

        val opened = when (AranOverlayConfig.launchMode(this)) {
            AranOverlayConfig.MODE_AUTOMATIC ->
                launchAutomatically() || (!stopping.get() && promptToLaunch())
            else -> promptToLaunch()
        }
        if (stopping.get()) return true
        if (MainActivity.isVisible) {
            handOffToActivity(connection)
            return true
        }
        if (opened) handOffToActivity(connection)
        return opened
    }

    private fun promptForIncomingCall(
        connection: AranGipClient,
        packet: AranGipPacket,
    ): Boolean {
        val payload = try {
            JSONObject(String(packet.data, Charsets.UTF_8))
        } catch (error: Exception) {
            sendError(connection, packet, "INVALID_CALL_SIGNAL", error.message ?: "Invalid call offer.")
            return true
        }
        val callId = payload.optString("call_id")
        if (callId.isBlank()) {
            sendError(connection, packet, "INVALID_CALL_SIGNAL", "Incoming call has no call_id.")
            return true
        }

        val response = CountDownLatch(1)
        val answer = AtomicBoolean(false)
        val declined = AtomicBoolean(false)
        launchDecisionLatch = response
        val decline = {
            if (declined.compareAndSet(false, true)) {
                try {
                    connection.send(
                        AranGipPacket.json(
                            type = MSG_CALL_ANSWER,
                            streamId = packet.streamId,
                            value = mapOf("call_id" to callId, "action" to "decline"),
                        ),
                    )
                    connection.send(
                        AranGipPacket.json(
                            type = MSG_RESPONSE,
                            flags = FLAG_RESPONSE,
                            streamId = packet.streamId,
                            requestId = packet.requestId,
                            value = mapOf("accepted" to false),
                        ),
                    )
                } catch (error: Exception) {
                    Log.e(TAG, "Could not decline the incoming call.", error)
                }
            }
        }
        AranActivityOverlay.showPrompt(
            this,
            onOpen = {
                try {
                    startActivity(activityIntent())
                    answer.set(true)
                } catch (error: Exception) {
                    Log.w(TAG, "Could not open Aran to answer a call.", error)
                    decline()
                } finally {
                    response.countDown()
                }
            },
            onContinueInBackground = {
                decline()
                response.countDown()
            },
            onShown = { shown ->
                if (!shown) response.countDown()
            },
            message = "Incoming call",
            openLabel = "Answer",
            continueLabel = "Decline",
        )
        try {
            response.await(PROMPT_TIMEOUT_SECONDS, TimeUnit.SECONDS)
        } catch (_: InterruptedException) {
            Thread.currentThread().interrupt()
        } finally {
            launchDecisionLatch = null
            AranActivityOverlay.dismiss(this)
        }
        if (!answer.get()) decline()
        return true
    }

    private fun isIncomingCallOffer(packet: AranGipPacket): Boolean = try {
        JSONObject(String(packet.data, Charsets.UTF_8)).optString("action") == "offer"
    } catch (_: Exception) {
        false
    }

    private fun launchAutomatically(): Boolean {
        val activityStarted = AranActivityLaunchSignal.waitForActivity()
        val launchFailed = AtomicBoolean(false)
        launchDecisionLatch = activityStarted
        AranActivityOverlay.showLoading(this) { shown ->
            if (!shown) {
                launchFailed.set(true)
                activityStarted.countDown()
            }
        }
        mainHandler.post {
            if (launchFailed.get() || stopping.get()) {
                activityStarted.countDown()
                return@post
            }
            try {
                startActivity(activityIntent())
            } catch (error: Exception) {
                Log.w(TAG, "Could not automatically open Aran.", error)
                launchFailed.set(true)
                activityStarted.countDown()
            }
        }
        val started = try {
            activityStarted.await(AUTO_LAUNCH_TIMEOUT_SECONDS, TimeUnit.SECONDS)
        } catch (_: InterruptedException) {
            Thread.currentThread().interrupt()
            false
        } finally {
            AranActivityLaunchSignal.clear(activityStarted)
            launchDecisionLatch = null
        }
        if (!started || launchFailed.get() || !MainActivity.isVisible) {
            AranActivityOverlay.dismiss(this)
            return false
        }
        return true
    }

    private fun promptToLaunch(): Boolean {
        val decision = AtomicBoolean(false)
        val response = CountDownLatch(1)
        launchDecisionLatch = response
        AranActivityOverlay.showPrompt(
            this,
            onOpen = {
                try {
                    startActivity(activityIntent())
                    decision.set(true)
                } catch (error: Exception) {
                    Log.w(TAG, "Could not open Aran from the overlay.", error)
                } finally {
                    response.countDown()
                }
            },
            onContinueInBackground = { response.countDown() },
            onShown = { shown ->
                if (!shown) response.countDown()
            },
        )
        try {
            response.await(PROMPT_TIMEOUT_SECONDS, TimeUnit.SECONDS)
        } catch (_: InterruptedException) {
            Thread.currentThread().interrupt()
        } finally {
            launchDecisionLatch = null
            AranActivityOverlay.dismiss(this)
        }
        return decision.get()
    }

    private fun activityIntent(): Intent =
        Intent(this, MainActivity::class.java).addFlags(
            Intent.FLAG_ACTIVITY_NEW_TASK or
                Intent.FLAG_ACTIVITY_SINGLE_TOP or
                Intent.FLAG_ACTIVITY_CLEAR_TOP,
        )

    private fun handOffToActivity(connection: AranGipClient) {
        connection.close()
        stopSelf()
    }

    private fun handleTtsRequest(connection: AranGipClient, packet: AranGipPacket) {
        val text = try {
            val rawText = JSONObject(String(packet.data, Charsets.UTF_8)).opt("text") as? String
                ?: error("TTS request text is empty or invalid.")
            rawText.trim()
        } catch (error: Exception) {
            sendError(connection, packet, "INVALID_TTS_REQUEST", error.message ?: "Invalid TTS request.")
            return
        }
        if (text.isEmpty() || text.length > MAX_TTS_TEXT_LENGTH) {
            sendError(
                connection,
                packet,
                "INVALID_TTS_REQUEST",
                "TTS text must contain 1 to $MAX_TTS_TEXT_LENGTH characters.",
            )
            return
        }

        val utteranceId = "${packet.streamId}-${packet.requestId}"
        mainHandler.post {
            inboxDrained = false
            if (ttsController?.hasHandled(utteranceId) == true) {
                try {
                    connection.send(
                        AranGipPacket.json(
                            type = MSG_RESPONSE,
                            flags = FLAG_RESPONSE,
                            streamId = packet.streamId,
                            requestId = packet.requestId,
                            value = mapOf("accepted" to true),
                        ),
                    )
                } catch (error: Exception) {
                    sendError(connection, packet, "TTS_FAILED", error.message ?: "TTS request failed.")
                }
                return@post
            }
            if (pendingUtterances.size >= MAX_TTS_QUEUE_SIZE) {
                sendError(connection, packet, "TTS_QUEUE_FULL", "TTS request queue is full.")
                return@post
            }
            pendingUtterances[utteranceId] = text
            updateNotification("Speaking: $text")
            try {
                ttsController?.speak(text, utteranceId)
                    ?: error("Android text-to-speech is unavailable.")
                connection.send(
                    AranGipPacket.json(
                        type = MSG_RESPONSE,
                        flags = FLAG_RESPONSE,
                        streamId = packet.streamId,
                        requestId = packet.requestId,
                        value = mapOf("accepted" to true),
                    ),
                )
            } catch (error: Exception) {
                pendingUtterances.remove(utteranceId)
                sendError(connection, packet, "TTS_FAILED", error.message ?: "TTS request failed.")
                maybeStopWhenDrained()
            }
        }
    }

    private fun onTtsEvent(event: Map<String, Any?>) {
        val type = event["type"] as? String ?: return
        val utteranceId = event["utteranceId"] as? String ?: return
        when (type) {
            "word" -> {
                val text = pendingUtterances[utteranceId] ?: return
                val end = (event["end"] as? Int)?.coerceIn(0, text.length) ?: return
                updateNotification("Speaking: ${text.take(end)}")
            }
            "done", "error", "stopped" -> {
                pendingUtterances.remove(utteranceId)
                if (pendingUtterances.isEmpty()) {
                    updateNotification(if (inboxDrained) "Request complete" else "Waiting for requests")
                }
                maybeStopWhenDrained()
            }
        }
    }

    private fun handleCommand(connection: AranGipClient, packet: AranGipPacket) {
        mainHandler.post { inboxDrained = false }
        operationExecutor.execute {
            try {
                val request = JSONObject(String(packet.data, Charsets.UTF_8))
                val target = request.opt("target") as? String
                    ?: error("Android command target must be a string.")
                val operation = request.opt("operation") as? String
                    ?: error("Android command operation must be a string.")
                val arguments = when (val rawArguments = request.opt("arguments")) {
                    null, JSONObject.NULL -> JSONObject()
                    is JSONObject -> rawArguments
                    else -> error("Android command arguments must be an object.")
                }
                val result = when (target) {
                    "android" -> runAndroidOperation(operation, arguments)
                    "installed_apps" -> runInstalledAppsOperation(operation, arguments)
                    else -> error("Unsupported command target: $target.")
                }
                val payload = if (result is ByteArray) {
                    JSONObject().put("result_base64", Base64.encodeToString(result, Base64.NO_WRAP))
                } else {
                    JSONObject().put("result", result)
                }
                connection.send(
                    AranGipPacket(
                        type = MSG_RESPONSE,
                        flags = FLAG_RESPONSE,
                        streamId = packet.streamId,
                        requestId = packet.requestId,
                        data = payload.toString().toByteArray(Charsets.UTF_8),
                    ),
                )
            } catch (error: Exception) {
                Log.e(TAG, "Could not execute Aran command.", error)
                sendError(
                    connection,
                    packet,
                    "ANDROID_COMMAND_FAILED",
                    error.message ?: "Android command failed.",
                )
            } finally {
                mainHandler.post { maybeStopWhenDrained() }
            }
        }
    }

    private fun runAndroidOperation(operation: String, arguments: JSONObject): Any? =
        when (operation) {
            "requestPermission" -> error("VPN permission must be granted while Aran is visible.")
            "stopService" -> {
                val stopCode = VpnBridge.stopEngine()
                check(stopCode == 0) { "Native VPN stop failed (code $stopCode)." }
                stopService(Intent(this, HomeVpnService::class.java))
                true
            }
            "startFrps" -> withFrp { Frpwrapper.startFrps(arguments.requiredString("config")); "FRPS Starting" }
            "stopFrps" -> withFrp { Frpwrapper.stopFrps(); "FRPS Stopped" }
            "startFrpc" -> withFrp { Frpwrapper.startFrpc(arguments.requiredString("config")); "FRPC Starting" }
            "stopFrpc" -> withFrp { Frpwrapper.stopFrpc(); "FRPC Stopped" }
            "isFrpsRunning" -> withFrp { Frpwrapper.isFrpsRunning() }
            "isFrpcRunning" -> withFrp { Frpwrapper.isFrpcRunning() }
            "checkPort" -> withFrp { Frpwrapper.checkPort(arguments.optInt("port")) }
            "addAllowedApp", "removeAllowedApp" -> error("$operation is not implemented by Aran.")
            else -> error("Unsupported Android operation: $operation.")
        }

    private fun runInstalledAppsOperation(operation: String, arguments: JSONObject): Any? =
        when (operation) {
            "getApps" -> getInstalledApps()
            "getIcon" -> getInstalledAppIcon(arguments.requiredString("packageName"))
            "launch" -> launchInstalledApp(arguments.requiredString("packageName"))
            "uninstall" -> uninstallInstalledApp(arguments.requiredString("packageName"))
            else -> error("Unsupported installed-app operation: $operation.")
        }

    private fun withFrp(operation: () -> Any?): Any? {
        if (!frpInitialized) {
            synchronized(this) {
                if (!frpInitialized) {
                    Frpwrapper.init(cacheDir.absolutePath)
                    frpInitialized = true
                }
            }
        }
        return operation()
    }

    private fun getInstalledApps(): List<Map<String, String>> {
        val packageManager = packageManager
        val launcherIntent = Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_LAUNCHER)
        return packageManager.queryIntentActivities(launcherIntent, 0)
            .asSequence()
            .mapNotNull { it.activityInfo?.applicationInfo }
            .distinctBy { it.packageName }
            .mapNotNull { app ->
                val info = try {
                    packageManager.getPackageInfo(app.packageName, 0)
                } catch (_: PackageManager.NameNotFoundException) {
                    return@mapNotNull null
                }
                mapOf(
                    "name" to packageManager.getApplicationLabel(app).toString(),
                    "packageName" to app.packageName,
                    "versionName" to (info.versionName ?: ""),
                )
            }
            .sortedBy { it.getValue("name").lowercase(Locale.ROOT) }
            .toList()
    }

    private fun getInstalledAppIcon(packageName: String): ByteArray {
        val drawable = packageManager.getApplicationIcon(packageName)
        val size = (48 * resources.displayMetrics.density).toInt().coerceAtLeast(1)
        val bitmap = Bitmap.createBitmap(size, size, Bitmap.Config.ARGB_8888)
        try {
            drawable.setBounds(0, 0, size, size)
            drawable.draw(Canvas(bitmap))
            val output = java.io.ByteArrayOutputStream()
            check(bitmap.compress(Bitmap.CompressFormat.PNG, 100, output)) {
                "Could not encode app icon for $packageName."
            }
            return output.toByteArray()
        } finally {
            bitmap.recycle()
        }
    }

    private fun launchInstalledApp(packageName: String): Boolean {
        val launchIntent = packageManager.getLaunchIntentForPackage(packageName) ?: return false
        startActivity(launchIntent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
        return true
    }

    private fun uninstallInstalledApp(packageName: String): Boolean {
        startActivity(
            Intent(Intent.ACTION_DELETE, Uri.parse("package:$packageName"))
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
        )
        return true
    }

    private fun sendError(
        connection: AranGipClient,
        packet: AranGipPacket,
        code: String,
        message: String,
    ) {
        try {
            connection.send(
                AranGipPacket.json(
                    type = MSG_ERROR,
                    flags = FLAG_RESPONSE or FLAG_ERROR,
                    streamId = packet.streamId,
                    requestId = packet.requestId,
                    value = mapOf("code" to code, "message" to message),
                ),
            )
        } catch (error: Exception) {
            Log.e(TAG, "Could not send an Aran packet response.", error)
        }
    }

    private fun maybeStopWhenDrained() {
        if (inboxDrained && pendingUtterances.isEmpty() && !stopping.get()) {
            client?.close()
            stopSelf()
        }
    }

    private fun updateNotification(text: String) {
        val notification = buildNotification(text.take(MAX_NOTIFICATION_TEXT_LENGTH))
        getSystemService(NotificationManager::class.java).notify(NOTIFICATION_ID, notification)
    }

    private fun buildNotification(text: String): Notification {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            getSystemService(NotificationManager::class.java).createNotificationChannel(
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
            .setContentTitle("Aran")
            .setContentText(text)
            .setSmallIcon(android.R.drawable.stat_notify_sync)
            .setOnlyAlertOnce(true)
            .setOngoing(true)
            .build()
    }

    private fun JSONObject.requiredString(name: String): String =
        optString(name).takeIf { it.isNotBlank() } ?: error("$name is required.")

    private companion object {
        const val TAG = "AranPacketService"
        const val NOTIFICATION_CHANNEL = "aran_packet_processing"
        const val NOTIFICATION_ID = 8132
        const val CONNECT_TIMEOUT_MS = 5_000
        const val INITIAL_RETRY_MS = 1_000L
        const val MAX_RETRY_MS = 30_000L
        const val MAX_TTS_TEXT_LENGTH = 8_192
        const val MAX_TTS_QUEUE_SIZE = 32
        const val MAX_NOTIFICATION_TEXT_LENGTH = 240
        const val AUTO_LAUNCH_TIMEOUT_SECONDS = 3L
        const val PROMPT_TIMEOUT_SECONDS = 12L

        const val MSG_RESPONSE = 0x0101
        const val MSG_ERROR = 0x0006
        const val MSG_COMMAND = 0x0100
        const val MSG_TTS_REQUEST = 0x0300
        const val MSG_CALL = 0x0900
        const val MSG_CALL_ANSWER = 0x0901
        const val MSG_SYSTEM_EVENT = 0x0500
        const val FLAG_RESPONSE = 1
        const val FLAG_ERROR = 1 shl 1
    }
}

private data class AranGipPacket(
    val type: Int,
    val flags: Int = 0,
    val streamId: Int = 0,
    val sequence: Long = 0,
    val requestId: Long = 0,
    val data: ByteArray = ByteArray(0),
) {
    companion object {
        fun json(
            type: Int,
            flags: Int = 0,
            streamId: Int = 0,
            requestId: Long = 0,
            value: Map<String, Any?>,
        ) = AranGipPacket(
            type = type,
            flags = flags,
            streamId = streamId,
            requestId = requestId,
            data = JSONObject(value).toString().toByteArray(Charsets.UTF_8),
        )
    }
}

private class AranGipClient(private val socket: Socket) : Closeable {
    private val input = socket.getInputStream()
    private val output = socket.getOutputStream()
    private val writeLock = Any()
    private val sequences = HashMap<Int, Long>()
    @Volatile var isClosed: Boolean = false
        private set

    fun hello(token: String) {
        send(
            AranGipPacket.json(
                type = 0x0001,
                requestId = 1,
                value = mapOf(
                    "client" to "orbitx",
                    "client_version" to "1.0.0",
                    "capabilities" to listOf("android", "tts", "command", "call"),
                    "auth_token" to token,
                ),
            ),
        )
        val welcome = read()
        check(welcome.type == 0x0002 && welcome.requestId == 1L) {
            "Cobra API rejected the Aran GIP handshake."
        }
    }

    fun read(): AranGipPacket = AranGipCodec.read(input)

    fun send(packet: AranGipPacket) {
        synchronized(writeLock) {
            check(!isClosed) { "Cobra API connection is closed." }
            val sequence = (sequences[packet.streamId] ?: 0L) + 1L
            sequences[packet.streamId] = sequence
            AranGipCodec.write(output, packet.copy(sequence = sequence))
        }
    }

    override fun close() {
        if (isClosed) return
        isClosed = true
        try {
            socket.close()
        } catch (_: Exception) {
        }
    }
}

private object AranGipCodec {
    private const val HEADER_SIZE = 40
    private const val MAX_PAYLOAD = 16 * 1024 * 1024
    private const val MAGIC = 0x47495031

    fun read(input: java.io.InputStream): AranGipPacket {
        val stream = java.io.DataInputStream(input)
        val header = ByteArray(HEADER_SIZE)
        stream.readFully(header)
        val fields = java.nio.ByteBuffer.wrap(header).order(java.nio.ByteOrder.BIG_ENDIAN)
        require(fields.int == MAGIC) { "Invalid GIP magic." }
        require((fields.get().toInt() and 0xff) == 1) { "Unsupported GIP version." }
        require((fields.get().toInt() and 0xff) == HEADER_SIZE) { "Invalid GIP header size." }
        val type = fields.short.toInt() and 0xffff
        val flags = fields.short.toInt() and 0xffff
        require(fields.short.toInt() == 0) { "GIP reserved bits must be zero." }
        val streamId = fields.int
        val sequence = fields.long
        val requestId = fields.long
        val length = fields.int
        require(fields.int == 0) { "GIP reserved bits must be zero." }
        require(length in 0..MAX_PAYLOAD) { "GIP payload exceeds the configured limit." }
        val payload = ByteArray(length)
        stream.readFully(payload)
        return AranGipPacket(type, flags, streamId, sequence, requestId, payload)
    }

    fun write(output: java.io.OutputStream, packet: AranGipPacket) {
        require(packet.data.size <= MAX_PAYLOAD) { "GIP payload exceeds the configured limit." }
        val header = java.nio.ByteBuffer.allocate(HEADER_SIZE)
            .order(java.nio.ByteOrder.BIG_ENDIAN)
            .putInt(MAGIC)
            .put(1)
            .put(HEADER_SIZE.toByte())
            .putShort(packet.type.toShort())
            .putShort(packet.flags.toShort())
            .putShort(0)
            .putInt(packet.streamId)
            .putLong(packet.sequence)
            .putLong(packet.requestId)
            .putInt(packet.data.size)
            .putInt(0)
            .array()
        val stream = java.io.DataOutputStream(output)
        stream.write(header)
        stream.write(packet.data)
        stream.flush()
    }
}
