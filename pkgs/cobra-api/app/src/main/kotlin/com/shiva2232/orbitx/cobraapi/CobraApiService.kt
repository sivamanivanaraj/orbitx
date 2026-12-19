package com.shiva2232.orbitx.cobraapi

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.Service
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.HandlerThread
import android.os.IBinder
import android.os.Message
import android.os.Messenger
import android.os.ParcelFileDescriptor
import android.util.Base64
import android.util.Log
import java.io.ByteArrayOutputStream
import java.io.Closeable
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.io.InputStream
import java.io.OutputStream
import java.net.InetAddress
import java.net.ServerSocket
import java.net.Socket
import java.security.MessageDigest
import java.security.SecureRandom
import java.util.Collections
import java.util.HashSet
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.ArrayBlockingQueue
import java.util.concurrent.RejectedExecutionException
import java.util.concurrent.ThreadPoolExecutor
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong
import java.util.concurrent.atomic.AtomicReference
import org.json.JSONObject

class CobraApiService : Service() {
    private val serviceThread = HandlerThread("CobraApiService").apply { start() }
    private val serviceHandler = Handler(serviceThread.looper)
    private val messenger by lazy {
        Messenger(Handler(serviceThread.looper, ::handleMessage))
    }
    private val connections = Collections.synchronizedSet(HashSet<ClientConnection>())
    private val controller = AtomicReference<ClientConnection?>()
    private val sessions = ConcurrentHashMap<Int, ShellSession>()
    private val commandProcesses = ConcurrentHashMap<Int, ClientConnection>()
    private val pendingNativeCommands = ConcurrentHashMap<Long, PendingNativeCommand>()
    private val nextBridgeRequestId = AtomicLong(Long.MAX_VALUE)
    private val commandExecutor = ThreadPoolExecutor(
        COMMAND_WORKER_COUNT,
        COMMAND_WORKER_COUNT,
        0L,
        TimeUnit.MILLISECONDS,
        ArrayBlockingQueue(COMMAND_QUEUE_CAPACITY),
        { task -> Thread(task, "CobraApiCommand").apply { isDaemon = true } },
    )
    private val token = ByteArray(32).also(SecureRandom()::nextBytes).let {
        Base64.encodeToString(it, Base64.URL_SAFE or Base64.NO_WRAP or Base64.NO_PADDING)
    }

    @Volatile
    private var listener: ServerSocket? = null
    @Volatile
    private var acceptThread: Thread? = null
    @Volatile
    private var servicePort: Int = 0

    override fun onCreate() {
        super.onCreate()
        startForeground(NOTIFICATION_ID, buildNotification())
        installTtsClient()
        ensureListener()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        startForeground(NOTIFICATION_ID, buildNotification())
        ensureListener()
        return START_STICKY
    }

    override fun onBind(intent: Intent?): IBinder {
        ensureListener()
        return messenger.binder
    }

    override fun onDestroy() {
        listener?.close()
        synchronized(connections) {
            connections.toList().forEach(ClientConnection::close)
        }
        sessions.values.toList().forEach(ShellSession::stop)
        sessions.clear()
        commandProcesses.keys.toList().forEach { NativePty.signalProcessGroup(it, SIGNAL_KILL) }
        commandProcesses.clear()
        pendingNativeCommands.clear()
        commandExecutor.shutdownNow()
        serviceThread.quitSafely()
        super.onDestroy()
    }

    private fun handleMessage(message: Message): Boolean {
        if (message.what != MSG_GET_SESSION) return false
        val replyTo = message.replyTo ?: return true
        val callerUid = message.sendingUid
        val callerPackages = packageManager.getPackagesForUid(callerUid).orEmpty()
        if (
            ORBITX_PACKAGE !in callerPackages ||
            packageManager.checkSignatures(android.os.Process.myUid(), callerUid) !=
            PackageManager.SIGNATURE_MATCH
        ) {
            replyTo.send(Message.obtain(null, MSG_SESSION_ERROR).apply {
                data = Bundle().apply { putString("message", "OrbitX signature verification failed.") }
            })
            return true
        }

        val port = servicePort
        if (port == 0) {
            replyTo.send(Message.obtain(null, MSG_SESSION_ERROR).apply {
                data = Bundle().apply { putString("message", "Cobra API listener is unavailable.") }
            })
            return true
        }
        replyTo.send(Message.obtain(null, MSG_SESSION_READY).apply {
            data = Bundle().apply {
                putInt("port", port)
                putString("token", token)
            }
        })
        return true
    }

    @Synchronized
    private fun ensureListener() {
        if (listener != null) return
        val server = ServerSocket(
            VPN_API_PORT,
            MAX_CLIENTS,
            InetAddress.getByName("0.0.0.0"),
        )
        listener = server
        servicePort = VPN_API_PORT
        acceptThread = Thread({ acceptClients(server) }, "CobraApiAccept").apply {
            isDaemon = true
            start()
        }
    }

    private fun acceptClients(server: ServerSocket) {
        while (!server.isClosed) {
            try {
                val socket = server.accept()
                if (connections.size >= MAX_CLIENTS) {
                    socket.close()
                    continue
                }
                val connection = ClientConnection(socket)
                if (!connection.isLoopback && !connection.isVpnPeer) {
                    connection.close()
                    continue
                }
                connections.add(connection)
                Thread({ handleClient(connection) }, "CobraApiClient").apply {
                    isDaemon = true
                    start()
                }
            } catch (error: Exception) {
                if (!server.isClosed) Log.e(TAG, "Cobra API accept failed.", error)
            }
        }
    }

    private fun handleClient(connection: ClientConnection) {
        try {
            val hello = GipPacketCodec.read(connection.input)
            require(hello.type == MSG_HELLO) { "GIP Hello must be the first message." }
            val helloJson = JSONObject(String(hello.data, Charsets.UTF_8))
            val providedToken = helloJson.optString("auth_token")
            val clientName = helloJson.optString("client")
            if (clientName == CLIENT_VPN_PEER) {
                require(connection.isVpnPeer) { "VPN peer GIP access is only allowed over the paired tunnel." }
                require(providedToken.isEmpty()) { "VPN peer GIP sessions do not use OrbitX's local token." }
                connection.isPeer = true
            } else {
                require(connection.isLoopback) { "Local GIP clients must connect over loopback." }
                require(
                    MessageDigest.isEqual(
                        token.toByteArray(Charsets.UTF_8),
                        providedToken.toByteArray(Charsets.UTF_8),
                    ),
                ) { "Cobra API authentication failed." }
            }
            if (clientName == CLIENT_ORBITX) {
                controller.getAndSet(connection)?.let { previous ->
                    failPendingCommandsForController()
                    previous.close()
                }
                connection.isController = true
            }
            connection.write(
                GipPacket(
                    type = MSG_WELCOME,
                    flags = GipPacketCodec.FLAG_RESPONSE,
                    requestId = hello.requestId,
                    data = JSONObject()
                        .put("server", "cobra-api")
                        .put("server_version", "1.0.0")
                        .put("protocol_version", 1)
                        .put(
                            "capabilities",
                            if (connection.isPeer) {
                                listOf("tts", "command")
                            } else {
                                listOf("tty", "tts", "process", "command")
                            },
                        )
                        .toString()
                        .toByteArray(Charsets.UTF_8),
                ),
            )

            while (!connection.isClosed.get()) {
                val packet = GipPacketCodec.read(connection.input)
                dispatch(connection, packet)
            }
        } catch (error: Exception) {
            if (!connection.isClosed.get()) {
                Log.w(TAG, "Cobra API client disconnected: ${error.message}")
            }
        } finally {
            connections.remove(connection)
            if (controller.compareAndSet(connection, null)) {
                Log.i(TAG, "OrbitX GIP controller disconnected.")
            }
            clearPendingCommands(connection)
            stopCommandsFor(connection)
            sessions.entries.toList().forEach { entry ->
                if (entry.value.owner === connection && sessions[entry.key] === entry.value) {
                    sessions.remove(entry.key)
                    entry.value.stop()
                }
            }
            connection.close()
        }
    }

    private fun dispatch(connection: ClientConnection, packet: GipPacket) {
        if (
            connection.isPeer &&
            packet.type !in setOf(MSG_TTS_REQUEST, MSG_COMMAND)
        ) {
            return sendError(
                connection,
                packet,
                "PEER_OPERATION_FORBIDDEN",
                "VPN peer clients may only send TTS and Android service commands.",
            )
        }
        when (packet.type) {
            MSG_TTY_OPEN -> openShell(connection, packet)
            MSG_TTY_INPUT -> {
                val session = sessions[packet.streamId]
                    ?: return sendError(connection, packet, "TTY_NOT_FOUND", "TTY stream is not open.")
                if (session.owner !== connection) {
                    return sendError(connection, packet, "TTY_FORBIDDEN", "TTY stream belongs to another connection.")
                }
                session.write(packet.data)
            }
            MSG_TTY_RESIZE -> resizeShell(connection, packet)
            MSG_TTY_CLOSE -> closeShell(connection, packet)
            MSG_TTS_REQUEST -> {
                if (connection.isController) {
                    sendError(connection, packet, "TTS_DIRECTION", "OrbitX cannot send TTS requests to itself.")
                } else {
                    val target = controller.get()
                    if (target == null) {
                        sendError(connection, packet, "ORBITX_UNAVAILABLE", "OrbitX is not connected to Cobra API.")
                    } else {
                        target.write(packet)
                    }
                }
            }
            MSG_COMMAND -> handleCommand(connection, packet)
            MSG_RESPONSE, MSG_ERROR -> completeNativeCommand(connection, packet)
            else -> sendError(
                connection,
                packet,
                "UNSUPPORTED_MESSAGE",
                "Unsupported GIP message type ${packet.type}.",
            )
        }
    }

    private fun handleCommand(connection: ClientConnection, packet: GipPacket) {
        if (packet.requestId == 0L) {
            return sendError(connection, packet, "INVALID_REQUEST", "Command requests require a request ID.")
        }
        val request = try {
            JSONObject(String(packet.data, Charsets.UTF_8))
        } catch (error: Exception) {
            return sendError(
                connection,
                packet,
                "INVALID_COMMAND",
                error.message ?: "Command payload is invalid.",
            )
        }
        if (connection.isPeer && request.optString("operation") == "execute") {
            return sendError(
                connection,
                packet,
                "PEER_OPERATION_FORBIDDEN",
                "VPN peers cannot execute shell commands.",
            )
        }
        if (request.optString("operation") == "execute") {
            try {
                commandExecutor.execute {
                    if (!connection.isClosed.get()) {
                        try {
                            executeCommand(connection, packet, request)
                        } catch (error: Exception) {
                            sendError(
                                connection,
                                packet,
                                "COMMAND_FAILED",
                                error.message ?: "Command execution failed.",
                            )
                        }
                    }
                }
            } catch (_: RejectedExecutionException) {
                sendError(connection, packet, "COMMAND_BUSY", "Cobra API command queue is full.")
            }
        } else {
            forwardCommandToOrbitx(connection, packet)
        }
    }

    private fun forwardCommandToOrbitx(connection: ClientConnection, packet: GipPacket) {
        val target = controller.get()
        if (target == null || target.isClosed.get()) {
            return sendError(connection, packet, "ORBITX_UNAVAILABLE", "OrbitX is not connected to Cobra API.")
        }
        val bridgeRequestId = nextBridgeRequestId.getAndDecrement()
        val timeoutTask = Runnable {
            val pending = pendingNativeCommands.remove(bridgeRequestId) ?: return@Runnable
            sendError(
                pending.source,
                pending.packet,
                "COMMAND_TIMEOUT",
                "OrbitX did not complete the command before the timeout.",
            )
        }
        val pending = PendingNativeCommand(connection, packet, timeoutTask)
        pendingNativeCommands[bridgeRequestId] = pending
        serviceHandler.postDelayed(timeoutTask, NATIVE_COMMAND_TIMEOUT_MS)
        try {
            target.write(
                GipPacket(
                    type = MSG_COMMAND,
                    streamId = packet.streamId,
                    requestId = bridgeRequestId,
                    data = packet.data,
                ),
            )
        } catch (error: Exception) {
            pendingNativeCommands.remove(bridgeRequestId)
            serviceHandler.removeCallbacks(timeoutTask)
            sendError(connection, packet, "COMMAND_FORWARD_FAILED", error.message ?: "Could not forward command.")
        }
    }

    private fun completeNativeCommand(connection: ClientConnection, packet: GipPacket) {
        if (connection !== controller.get()) return
        val pending = pendingNativeCommands.remove(packet.requestId) ?: return
        serviceHandler.removeCallbacks(pending.timeoutTask)
        pending.source.write(
            GipPacket(
                type = packet.type,
                flags = packet.flags or GipPacketCodec.FLAG_RESPONSE,
                streamId = pending.packet.streamId,
                requestId = pending.packet.requestId,
                data = packet.data,
            ),
        )
    }

    private fun clearPendingCommands(disconnected: ClientConnection) {
        pendingNativeCommands.entries.toList().forEach { entry ->
            val pending = entry.value
            if (pending.source === disconnected || controller.get() == null) {
                if (pendingNativeCommands.remove(entry.key, pending)) {
                    serviceHandler.removeCallbacks(pending.timeoutTask)
                    if (pending.source !== disconnected) {
                        sendError(
                            pending.source,
                            pending.packet,
                            "ORBITX_DISCONNECTED",
                            "OrbitX disconnected before completing the command.",
                        )
                    }
                }
            }
        }
    }

    private fun failPendingCommandsForController() {
        pendingNativeCommands.entries.toList().forEach { entry ->
            val pending = entry.value
            if (pendingNativeCommands.remove(entry.key, pending)) {
                serviceHandler.removeCallbacks(pending.timeoutTask)
                sendError(
                    pending.source,
                    pending.packet,
                    "ORBITX_RECONNECTED",
                    "OrbitX reconnected before completing the command.",
                )
            }
        }
    }

    private fun stopCommandsFor(connection: ClientConnection) {
        commandProcesses.entries.toList().forEach { (processId, owner) ->
            if (owner === connection) {
                NativePty.signalProcessGroup(processId, SIGNAL_TERM)
                serviceHandler.postDelayed({
                    if (commandProcesses.containsKey(processId)) {
                        NativePty.signalProcessGroup(processId, SIGNAL_KILL)
                    }
                }, PROCESS_SHUTDOWN_GRACE_MS)
            }
        }
    }

    private fun executeCommand(
        connection: ClientConnection,
        packet: GipPacket,
        request: JSONObject,
    ) {
        val command = request.optString("command")
        require(command.isNotBlank() && command.length <= MAX_COMMAND_LENGTH) {
            "Command must contain 1 to $MAX_COMMAND_LENGTH characters."
        }
        val workingDirectory = resolveWorkingDirectory(request.optString("working_directory"))
        val pty = NativePty.start(
            "/system/bin/sh",
            workingDirectory.absolutePath,
            shellEnvironment(workingDirectory, request.optJSONObject("environment")),
            arrayOf("/system/bin/sh", "-c", command),
            DEFAULT_COLUMNS,
            DEFAULT_ROWS,
        )
        require(pty.size == 2) { "Native PTY returned an invalid process handle." }
        val processId = pty[1].toInt()
        commandProcesses[processId] = connection
        val master = try {
            ParcelFileDescriptor.adoptFd(pty[0].toInt())
        } catch (error: Exception) {
            NativePty.signalProcessGroup(processId, SIGNAL_KILL)
            NativePty.waitFor(processId)
            commandProcesses.remove(processId)
            throw error
        }
        val output = ByteArrayOutputStream()
        val outputTruncated = AtomicBoolean(false)
        val timedOut = AtomicBoolean(false)
        val processFinished = AtomicBoolean(false)
        val outputThread = Thread({
            val buffer = ByteArray(8192)
            try {
                ParcelFileDescriptor.AutoCloseInputStream(master).use { stream ->
                    var total = 0
                    while (true) {
                        val count = stream.read(buffer)
                        if (count < 0) break
                        val retained = minOf(count, MAX_COMMAND_OUTPUT_BYTES - total)
                        if (retained > 0) {
                            output.write(buffer, 0, retained)
                            total += retained
                        }
                        if (retained < count) outputTruncated.set(true)
                    }
                }
            } catch (error: Exception) {
                if (!processFinished.get()) Log.w(TAG, "Command output read failed.", error)
            }
        }, "CobraApiCommandOutput").apply {
            isDaemon = true
            start()
        }
        val killTask = Runnable {
            if (!processFinished.get()) NativePty.signalProcessGroup(processId, SIGNAL_KILL)
        }
        val timeoutTask = Runnable {
            if (!processFinished.get()) {
                timedOut.set(true)
                NativePty.signalProcessGroup(processId, SIGNAL_TERM)
                serviceHandler.postDelayed(killTask, PROCESS_SHUTDOWN_GRACE_MS)
            }
        }
        serviceHandler.postDelayed(timeoutTask, COMMAND_TIMEOUT_MS)
        var waitCompleted = false
        val exitCode = try {
            NativePty.waitFor(processId).also { waitCompleted = true }
        } finally {
            processFinished.set(true)
            serviceHandler.removeCallbacks(timeoutTask)
            serviceHandler.removeCallbacks(killTask)
            if (!waitCompleted) NativePty.signalProcessGroup(processId, SIGNAL_KILL)
            commandProcesses.remove(processId, connection)
        }
        outputThread.join(COMMAND_OUTPUT_DRAIN_MS)
        if (outputThread.isAlive) master.close()
        outputThread.join(COMMAND_OUTPUT_DRAIN_MS)
        connection.write(
            GipPacket(
                type = MSG_RESPONSE,
                flags = GipPacketCodec.FLAG_RESPONSE,
                streamId = packet.streamId,
                requestId = packet.requestId,
                data = JSONObject()
                    .put("output", String(output.toByteArray(), Charsets.UTF_8))
                    .put("exit_code", exitCode)
                    .put("timed_out", timedOut.get())
                    .put("truncated", outputTruncated.get())
                    .toString()
                    .toByteArray(Charsets.UTF_8),
            ),
        )
    }

    private fun openShell(connection: ClientConnection, packet: GipPacket) {
        if (packet.streamId == 0 || sessions.containsKey(packet.streamId)) {
            sendError(connection, packet, "INVALID_STREAM", "TTY stream ID must be unique and nonzero.")
            return
        }

        try {
            val request = JSONObject(String(packet.data, Charsets.UTF_8))
            val shell = request.optString("shell", "/system/bin/sh")
            if (shell !in setOf("/system/bin/sh", "/system/bin/mksh", "sh")) {
                sendError(connection, packet, "INVALID_SHELL", "Only the Android system shell is supported.")
                return
            }
            val workingDirectory = resolveWorkingDirectory(request.optString("working_directory"))
            val command = if (shell == "sh") "/system/bin/sh" else shell
            val columns = request.optInt("columns", DEFAULT_COLUMNS).coerceIn(1, MAX_TERMINAL_DIMENSION)
            val rows = request.optInt("rows", DEFAULT_ROWS).coerceIn(1, MAX_TERMINAL_DIMENSION)
            val pty = NativePty.start(
                command,
                workingDirectory.absolutePath,
                shellEnvironment(workingDirectory, request.optJSONObject("environment")),
                arrayOf(command, "-i"),
                columns,
                rows,
            )
            require(pty.size == 2) { "Native PTY returned an invalid process handle." }
            val master = ParcelFileDescriptor.adoptFd(pty[0].toInt())
            val session = try {
                val inputDescriptor = ParcelFileDescriptor.dup(master.fileDescriptor)
                val outputDescriptor = try {
                    ParcelFileDescriptor.dup(master.fileDescriptor)
                } catch (error: Exception) {
                    inputDescriptor.close()
                    throw error
                }
                ShellSession(
                    connection,
                    packet.streamId,
                    pty[1].toInt(),
                    master,
                    inputDescriptor,
                    outputDescriptor,
                )
            } catch (error: Exception) {
                master.close()
                NativePty.signalProcessGroup(pty[1].toInt(), SIGNAL_KILL)
                throw error
            }
            if (sessions.putIfAbsent(packet.streamId, session) != null) {
                session.stop()
                sendError(connection, packet, "INVALID_STREAM", "TTY stream ID is already in use.")
                return
            }
            connection.write(
                GipPacket(
                    type = MSG_RESPONSE,
                    flags = GipPacketCodec.FLAG_RESPONSE,
                    streamId = packet.streamId,
                    requestId = packet.requestId,
                    data = JSONObject()
                        .put("process_id", session.processId)
                        .put("working_directory", workingDirectory.absolutePath)
                        .toString()
                        .toByteArray(Charsets.UTF_8),
                ),
            )
            session.startOutputPump()
        } catch (error: Exception) {
            sendError(connection, packet, "SHELL_START_FAILED", error.message ?: "Could not start shell.")
        }
    }

    private fun resizeShell(connection: ClientConnection, packet: GipPacket) {
        val session = sessions[packet.streamId]
            ?: return sendError(connection, packet, "TTY_NOT_FOUND", "TTY stream is not open.")
        if (session.owner !== connection) {
            return sendError(connection, packet, "TTY_FORBIDDEN", "TTY stream belongs to another connection.")
        }
        try {
            val request = JSONObject(String(packet.data, Charsets.UTF_8))
            val columns = request.optInt("columns", 0)
            val rows = request.optInt("rows", 0)
            require(columns in 1..MAX_TERMINAL_DIMENSION && rows in 1..MAX_TERMINAL_DIMENSION) {
                "Terminal dimensions are outside the supported range."
            }
            val result = session.resize(columns, rows)
            if (result != 0) {
                throw java.io.IOException("PTY resize failed with errno $result.")
            }
        } catch (error: Exception) {
            sendError(connection, packet, "PTY_RESIZE_FAILED", error.message ?: "PTY resize failed.")
        }
    }

    private fun resolveWorkingDirectory(requested: String): File {
        val home = File(filesDir, "home").apply { mkdirs() }.canonicalFile
        val target = if (requested.isBlank()) home else File(requested).canonicalFile
        require(
            target == home ||
                target.path.startsWith(home.path + File.separator)
        ) {
            "Working directory must be inside Cobra API's private home directory."
        }
        require(target.isDirectory) { "Working directory does not exist." }
        return target
    }

    private fun shellEnvironment(
        workingDirectory: File,
        requestedEnvironment: JSONObject?,
    ): Array<String> {
        val home = File(filesDir, "home").apply { mkdirs() }
        val environment = System.getenv()
            .filterKeys { ENVIRONMENT_KEY.matches(it) && it != "LD_PRELOAD" }
            .toMutableMap()
        requestedEnvironment?.keys()?.forEach { key ->
            val value = requestedEnvironment.optString(key)
            if (ENVIRONMENT_KEY.matches(key) && key !in RESERVED_ENVIRONMENT) {
                environment[key] = value
            }
        }
        environment["HOME"] = home.absolutePath
        environment["PWD"] = workingDirectory.absolutePath
        environment["TERM"] = "xterm-256color"
        environment["PATH"] = "${home.absolutePath}/bin:/system/bin:/system/xbin:/vendor/bin"
        environment["COBRA_API_ADDR"] = "127.0.0.1:$servicePort"
        environment["COBRA_API_TOKEN"] = token
        return environment.map { (key, value) -> "$key=$value" }.toTypedArray()
    }

    private fun closeShell(connection: ClientConnection, packet: GipPacket) {
        val session = sessions[packet.streamId]
        if (session != null && session.owner !== connection) {
            sendError(connection, packet, "TTY_FORBIDDEN", "TTY stream belongs to another connection.")
            return
        }
        sessions.remove(packet.streamId)?.stop()
        if (packet.requestId != 0L) {
            connection.write(
                GipPacket(
                    type = MSG_RESPONSE,
                    flags = GipPacketCodec.FLAG_RESPONSE,
                    streamId = packet.streamId,
                    requestId = packet.requestId,
                    data = "{}".toByteArray(Charsets.UTF_8),
                ),
            )
        }
    }

    private fun sendError(
        connection: ClientConnection,
        packet: GipPacket,
        code: String,
        message: String,
    ) {
        connection.write(
            GipPacket(
                type = MSG_ERROR,
                flags = GipPacketCodec.FLAG_RESPONSE or GipPacketCodec.FLAG_ERROR,
                streamId = packet.streamId,
                requestId = packet.requestId,
                data = JSONObject().put("code", code).put("message", message)
                    .toString().toByteArray(Charsets.UTF_8),
            ),
        )
    }

    private fun buildNotification(): Notification {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val manager = getSystemService(NotificationManager::class.java)
            manager.createNotificationChannel(
                NotificationChannel(
                    NOTIFICATION_CHANNEL,
                    "Cobra API",
                    NotificationManager.IMPORTANCE_LOW,
                ),
            )
            return Notification.Builder(this, NOTIFICATION_CHANNEL)
                .setContentTitle("Cobra API")
                .setContentText("OrbitX execution service is ready")
                .setSmallIcon(android.R.drawable.stat_sys_upload_done)
                .setOngoing(true)
                .build()
        }

        @Suppress("DEPRECATION")
        return Notification.Builder(this)
            .setContentTitle("Cobra API")
            .setContentText("OrbitX execution service is ready")
            .setSmallIcon(android.R.drawable.stat_sys_upload_done)
            .setOngoing(true)
            .build()
    }

    private fun installTtsClient() {
        val architecture = Build.SUPPORTED_ABIS.firstNotNullOfOrNull { abi ->
            when (abi) {
                "arm64-v8a" -> "arm64-v8a"
                "armeabi-v7a" -> "armeabi-v7a"
                else -> null
            }
        } ?: error("Cobra API has no TTS client for this device ABI.")
        val target = File(filesDir, "home/bin/tts")
        target.parentFile?.mkdirs()
        assets.open("bin/$architecture/tts").use { input ->
            target.outputStream().use { output -> input.copyTo(output) }
        }
        check(target.setExecutable(true, true)) {
            "Could not mark the bundled TTS client executable."
        }
    }

    private data class PendingNativeCommand(
        val source: ClientConnection,
        val packet: GipPacket,
        val timeoutTask: Runnable,
    )

    private inner class ClientConnection(private val socket: Socket) : Closeable {
        val input: InputStream = socket.getInputStream()
        private val output: OutputStream = socket.getOutputStream()
        val isClosed = AtomicBoolean(false)
        @Volatile var isController = false
        @Volatile var isPeer = false
        val isLoopback: Boolean = socket.inetAddress.isLoopbackAddress
        val isVpnPeer: Boolean = isVpnPeerAddressPair(
            socket.localAddress.hostAddress?.substringBefore('%').orEmpty(),
            socket.inetAddress.hostAddress?.substringBefore('%').orEmpty(),
        )
        private val writeLock = Any()
        private val sequences = HashMap<Int, Long>()

        fun write(packet: GipPacket) {
            synchronized(writeLock) {
                if (isClosed.get()) return
                val sequence = (sequences[packet.streamId] ?: 0L) + 1
                sequences[packet.streamId] = sequence
                GipPacketCodec.write(output, packet, sequence)
            }
        }

        private fun isVpnPeerAddressPair(localAddress: String, remoteAddress: String): Boolean =
            (localAddress == VPN_MASTER_IP && remoteAddress == VPN_SLAVE_IP) ||
                (localAddress == VPN_SLAVE_IP && remoteAddress == VPN_MASTER_IP)

        override fun close() {
            if (!isClosed.compareAndSet(false, true)) return
            try {
                socket.close()
            } catch (_: Exception) {
            }
        }
    }

    private inner class ShellSession(
        val owner: ClientConnection,
        private val streamId: Int,
        val processId: Int,
        private val master: ParcelFileDescriptor,
        inputDescriptor: ParcelFileDescriptor,
        outputDescriptor: ParcelFileDescriptor,
    ) {
        private val stopped = AtomicBoolean(false)
        private val reaped = AtomicBoolean(false)
        private val descriptorsClosed = AtomicBoolean(false)
        private val input = ParcelFileDescriptor.AutoCloseInputStream(inputDescriptor)
        private val output = ParcelFileDescriptor.AutoCloseOutputStream(outputDescriptor)
        val masterFd: Int = master.fd

        fun startOutputPump() {
            val outputThread = Thread({
                val buffer = ByteArray(8192)
                try {
                    input.use { stream ->
                        while (!stopped.get()) {
                            val count = stream.read(buffer)
                            if (count < 0) break
                            if (count > 0) {
                                owner.write(
                                    GipPacket(
                                        type = MSG_TTY_OUTPUT,
                                        streamId = streamId,
                                        data = buffer.copyOf(count),
                                    ),
                                )
                            }
                        }
                    }
                } catch (error: Exception) {
                    if (!stopped.get()) Log.e(TAG, "Shell output read failed.", error)
                }
            }, "CobraApiShellOutput").apply { isDaemon = true }
            outputThread.start()

            Thread({
                val exitCode = NativePty.waitFor(processId)
                reaped.set(true)
                try {
                    outputThread.join()
                } catch (_: InterruptedException) {
                    Thread.currentThread().interrupt()
                }
                closeDescriptors()
                if (sessions[streamId] === this) sessions.remove(streamId)
                if (!stopped.get() && !owner.isClosed.get()) {
                    owner.write(
                        GipPacket(
                            type = MSG_PROCESS_EVENT,
                            flags = GipPacketCodec.FLAG_FINAL,
                            streamId = streamId,
                            data = JSONObject()
                                .put("event", "exit")
                                .put("process_id", processId)
                                .put("exit_code", exitCode)
                                .toString()
                                .toByteArray(Charsets.UTF_8),
                        ),
                    )
                }
            }, "CobraApiShellWait").apply {
                isDaemon = true
                start()
            }
        }

        fun write(bytes: ByteArray) {
            try {
                output.write(bytes)
                output.flush()
            } catch (error: Exception) {
                Log.w(TAG, "Shell input write failed.", error)
            }
        }

        fun resize(columns: Int, rows: Int): Int =
            NativePty.resize(masterFd, processId, columns, rows)

        fun stop() {
            if (!stopped.compareAndSet(false, true)) return
            NativePty.signalProcessGroup(processId, SIGNAL_HUP)
            closeDescriptors()
            Thread({
                try {
                    Thread.sleep(PROCESS_SHUTDOWN_GRACE_MS)
                    if (!reaped.get()) {
                        NativePty.signalProcessGroup(processId, SIGNAL_TERM)
                    }
                    Thread.sleep(PROCESS_SHUTDOWN_GRACE_MS)
                    if (!reaped.get()) {
                        NativePty.signalProcessGroup(processId, SIGNAL_KILL)
                    }
                } catch (_: InterruptedException) {
                    Thread.currentThread().interrupt()
                }
            }, "CobraApiShellStop").apply {
                isDaemon = true
                start()
            }
        }

        private fun closeDescriptors() {
            if (!descriptorsClosed.compareAndSet(false, true)) return
            try {
                input.close()
            } catch (_: Exception) {
            }
            try {
                output.close()
            } catch (_: Exception) {
            }
            try {
                master.close()
            } catch (_: Exception) {
            }
        }
    }

    companion object {
        private const val TAG = "CobraApiService"
        private const val NOTIFICATION_CHANNEL = "cobra_api"
        private const val NOTIFICATION_ID = 8120
        private const val MAX_CLIENTS = 8
        private const val VPN_API_PORT = 45832
        private const val VPN_MASTER_IP = "10.70.70.250"
        private const val VPN_SLAVE_IP = "10.70.70.251"
        private const val DEFAULT_COLUMNS = 80
        private const val DEFAULT_ROWS = 25
        private const val MAX_TERMINAL_DIMENSION = 500
        private const val MAX_COMMAND_LENGTH = 4_096
        private const val MAX_COMMAND_OUTPUT_BYTES = 1_048_576
        private const val NATIVE_COMMAND_TIMEOUT_MS = 300_000L
        private const val COMMAND_TIMEOUT_MS = 60_000L
        private const val COMMAND_OUTPUT_DRAIN_MS = 2_000L
        private const val COMMAND_WORKER_COUNT = 2
        private const val COMMAND_QUEUE_CAPACITY = 16
        private const val PROCESS_SHUTDOWN_GRACE_MS = 1_000L
        private const val SIGNAL_HUP = 1
        private const val SIGNAL_KILL = 9
        private const val SIGNAL_TERM = 15
        private const val ORBITX_PACKAGE = "com.shiva2232.orbitx"
        private const val CLIENT_ORBITX = "orbitx"
        private const val CLIENT_VPN_PEER = "orbitx-peer"

        const val MSG_GET_SESSION = 1
        const val MSG_SESSION_READY = 2
        const val MSG_SESSION_ERROR = 3

        private const val MSG_HELLO = 0x0001
        private const val MSG_WELCOME = 0x0002
        private const val MSG_ERROR = 0x0006
        private const val MSG_COMMAND = 0x0100
        private const val MSG_RESPONSE = 0x0101
        private const val MSG_TTY_OPEN = 0x0200
        private const val MSG_TTY_INPUT = 0x0201
        private const val MSG_TTY_OUTPUT = 0x0202
        private const val MSG_TTY_RESIZE = 0x0203
        private const val MSG_TTY_CLOSE = 0x0204
        private const val MSG_TTS_REQUEST = 0x0300
        private const val MSG_PROCESS_EVENT = 0x0403

        private val ENVIRONMENT_KEY = Regex("[A-Za-z_][A-Za-z0-9_]*")
        private val RESERVED_ENVIRONMENT = setOf(
            "HOME",
            "PATH",
            "PWD",
            "TERM",
            "COBRA_API_ADDR",
            "COBRA_API_TOKEN",
            "LD_PRELOAD",
        )
    }
}
