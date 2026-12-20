package com.sivamaniv.aran

import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.ServiceConnection
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.Message
import android.os.Messenger

internal class CobraApiSessionConnector(context: Context) {
    private val appContext = context.applicationContext

    fun request(
        onSuccess: (port: Int, token: String) -> Unit,
        onError: (code: String, message: String) -> Unit,
    ) {
        SessionRequest(onSuccess, onError).start()
    }

    private inner class SessionRequest(
        private val onSuccess: (port: Int, token: String) -> Unit,
        private val onError: (code: String, message: String) -> Unit,
    ) {
        private val handler = Handler(Looper.getMainLooper())
        private var completed = false
        private var bound = false
        private lateinit var connection: ServiceConnection
        private val replyMessenger = Messenger(
            Handler(Looper.getMainLooper()) { message ->
                if (completed) return@Handler true
                when (message.what) {
                    MSG_SESSION_READY -> {
                        val port = message.data.getInt("port")
                        val token = message.data.getString("token")
                        if (port <= 0 || token.isNullOrEmpty()) {
                            finish("COBRA_API_SESSION_INVALID", "Cobra API returned an invalid session.")
                        } else {
                            finish(session = port to token)
                        }
                    }
                    else -> finish(
                        "COBRA_API_AUTH_FAILED",
                        message.data.getString("message")
                            ?: "Cobra API rejected the connection.",
                    )
                }
                true
            },
        )

        fun start() {
            connection = object : ServiceConnection {
                override fun onServiceConnected(name: ComponentName?, binder: IBinder?) {
                    if (binder == null || completed) return
                    try {
                        Messenger(binder).send(
                            Message.obtain(null, MSG_GET_SESSION).apply {
                                replyTo = replyMessenger
                            },
                        )
                    } catch (error: Exception) {
                        finish("COBRA_API_BIND_FAILED", error.message ?: "Could not request an IPC session.")
                    }
                }

                override fun onServiceDisconnected(name: ComponentName?) {
                    finish("COBRA_API_DISCONNECTED", "Cobra API service disconnected.")
                }
            }

            val intent = Intent().setComponent(
                ComponentName(COBRA_API_PACKAGE, COBRA_API_SERVICE),
            )
            try {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    appContext.startForegroundService(intent)
                } else {
                    appContext.startService(intent)
                }
            } catch (error: Exception) {
                finish("COBRA_API_START_FAILED", error.message ?: "Could not start Cobra API.")
                return
            }

            bound = try {
                appContext.bindService(intent, connection, Context.BIND_AUTO_CREATE)
            } catch (error: Exception) {
                finish("COBRA_API_BIND_FAILED", error.message ?: "Could not bind to Cobra API.")
                false
            }
            if (!bound) {
                finish("COBRA_API_BIND_FAILED", "Could not bind to Cobra API.")
                return
            }

            handler.postDelayed(
                { finish("COBRA_API_TIMEOUT", "Cobra API did not provide an IPC session.") },
                BIND_TIMEOUT_MS,
            )
        }

        private fun finish(
            code: String? = null,
            message: String? = null,
            session: Pair<Int, String>? = null,
        ) {
            if (completed) return
            completed = true
            handler.removeCallbacksAndMessages(null)
            if (bound) {
                try {
                    appContext.unbindService(connection)
                } catch (_: IllegalArgumentException) {
                }
                bound = false
            }
            if (session != null) {
                onSuccess(session.first, session.second)
            } else {
                onError(code ?: "COBRA_API_FAILED", message ?: "Cobra API session failed.")
            }
        }
    }

    private companion object {
        const val COBRA_API_PACKAGE = "com.sivamaniv.cobra"
        const val COBRA_API_SERVICE = "com.sivamaniv.cobra.CobraApiService"
        const val BIND_TIMEOUT_MS = 10_000L
        const val MSG_GET_SESSION = 1
        const val MSG_SESSION_READY = 2
    }
}
