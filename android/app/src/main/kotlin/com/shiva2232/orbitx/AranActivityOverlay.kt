package com.sivamaniv.aran

import android.content.Context
import android.graphics.Color
import android.graphics.PixelFormat
import android.graphics.drawable.GradientDrawable
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.view.Gravity
import android.view.View
import android.view.WindowManager
import android.widget.Button
import android.widget.LinearLayout
import android.widget.ProgressBar
import android.widget.TextView
import java.util.concurrent.CountDownLatch
import java.util.concurrent.atomic.AtomicReference

internal object AranOverlayConfig {
    const val PREFERENCES = "aran_overlay"
    const val MODE_KEY = "launch_mode"
    const val MODE_PROMPT = "prompt"
    const val MODE_AUTOMATIC = "automatic"
    const val CHANNEL = "orbitx/overlay_settings"

    fun launchMode(context: Context): String =
        context.getSharedPreferences(PREFERENCES, Context.MODE_PRIVATE)
            .getString(MODE_KEY, MODE_PROMPT)
            ?.takeIf { it == MODE_PROMPT || it == MODE_AUTOMATIC }
            ?: MODE_PROMPT
}

internal object AranActivityLaunchSignal {
    private val waitingActivity = AtomicReference<CountDownLatch?>()

    fun waitForActivity(): CountDownLatch =
        CountDownLatch(1).also(waitingActivity::set)

    fun activityStarted() {
        waitingActivity.get()?.countDown()
    }

    fun clear(latch: CountDownLatch) {
        waitingActivity.compareAndSet(latch, null)
    }
}

internal object AranActivityOverlay {
    private val mainHandler = Handler(Looper.getMainLooper())
    private var windowManager: WindowManager? = null
    private var overlayView: View? = null

    fun showPrompt(
        context: Context,
        onOpen: () -> Unit,
        onContinueInBackground: () -> Unit,
        onShown: (Boolean) -> Unit,
        message: String = "A request is ready. Open Aran to continue?",
        openLabel: String = "Open Aran",
        continueLabel: String = "Continue in background",
    ) {
        mainHandler.post {
            removeOverlay()
            val appContext = context.applicationContext
            val panel = panel(appContext)
            panel.addView(
                TextView(appContext).apply {
                    text = message
                    setTextColor(Color.WHITE)
                    textSize = 17f
                },
                verticalLayoutParams(appContext, bottom = 16),
            )
            val actions = LinearLayout(appContext).apply {
                orientation = LinearLayout.HORIZONTAL
            }
            actions.addView(
                Button(appContext).apply {
                    text = openLabel
                    setOnClickListener {
                        removeOverlay()
                        onOpen()
                    }
                },
                LinearLayout.LayoutParams(0, dp(appContext, 48), 1f),
            )
            actions.addView(
                Button(appContext).apply {
                    text = continueLabel
                    setOnClickListener {
                        removeOverlay()
                        onContinueInBackground()
                    }
                },
                LinearLayout.LayoutParams(0, dp(appContext, 48), 1f).apply {
                    marginStart = dp(appContext, 8)
                },
            )
            panel.addView(actions)
            addOverlay(appContext, panel, onShown)
        }
    }

    fun showLoading(context: Context, onShown: (Boolean) -> Unit) {
        mainHandler.post {
            removeOverlay()
            val appContext = context.applicationContext
            val panel = panel(appContext)
            val row = LinearLayout(appContext).apply {
                orientation = LinearLayout.HORIZONTAL
                gravity = Gravity.CENTER_VERTICAL
            }
            row.addView(
                ProgressBar(appContext),
                LinearLayout.LayoutParams(dp(appContext, 24), dp(appContext, 24)).apply {
                    marginEnd = dp(appContext, 16)
                },
            )
            row.addView(
                TextView(appContext).apply {
                    text = "Opening Aran..."
                    setTextColor(Color.WHITE)
                    textSize = 17f
                },
                LinearLayout.LayoutParams(
                    LinearLayout.LayoutParams.WRAP_CONTENT,
                    LinearLayout.LayoutParams.WRAP_CONTENT,
                ),
            )
            panel.addView(row)
            addOverlay(appContext, panel, onShown)
        }
    }

    fun dismiss(context: Context) {
        mainHandler.post { removeOverlay(context.applicationContext) }
    }

    private fun addOverlay(
        context: Context,
        view: View,
        onShown: (Boolean) -> Unit,
    ) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M &&
            !android.provider.Settings.canDrawOverlays(context)
        ) {
            onShown(false)
            return
        }
        val manager = context.getSystemService(Context.WINDOW_SERVICE) as WindowManager
        val type = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY
        } else {
            @Suppress("DEPRECATION")
            WindowManager.LayoutParams.TYPE_PHONE
        }
        val params = WindowManager.LayoutParams(
            context.resources.displayMetrics.widthPixels - dp(context, 32),
            WindowManager.LayoutParams.WRAP_CONTENT,
            type,
            WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
                WindowManager.LayoutParams.FLAG_NOT_TOUCH_MODAL or
                WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN,
            PixelFormat.TRANSLUCENT,
        ).apply {
            gravity = Gravity.BOTTOM or Gravity.CENTER_HORIZONTAL
            y = dp(context, 24)
        }
        try {
            manager.addView(view, params)
            windowManager = manager
            overlayView = view
            onShown(true)
        } catch (_: WindowManager.BadTokenException) {
            onShown(false)
        } catch (_: SecurityException) {
            onShown(false)
        }
    }

    private fun removeOverlay(context: Context? = null) {
        val view = overlayView ?: return
        try {
            val manager = windowManager
                ?: context?.getSystemService(Context.WINDOW_SERVICE) as? WindowManager
            manager?.removeView(view)
        } catch (_: IllegalArgumentException) {
        } catch (_: WindowManager.BadTokenException) {
        }
        overlayView = null
        windowManager = null
    }

    private fun panel(context: Context): LinearLayout =
        LinearLayout(context).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(context, 20), dp(context, 16), dp(context, 20), dp(context, 16))
            background = GradientDrawable().apply {
                setColor(Color.rgb(13, 20, 34))
                cornerRadius = dp(context, 18).toFloat()
                setStroke(dp(context, 1), Color.rgb(56, 189, 248))
            }
            elevation = dp(context, 12).toFloat()
        }

    private fun verticalLayoutParams(
        context: Context,
        bottom: Int = 0,
    ): LinearLayout.LayoutParams =
        LinearLayout.LayoutParams(
            LinearLayout.LayoutParams.MATCH_PARENT,
            LinearLayout.LayoutParams.WRAP_CONTENT,
        ).apply {
            if (bottom > 0) bottomMargin = dp(context, bottom)
        }

    private fun dp(context: Context?, value: Int): Int =
        ((context?.resources?.displayMetrics?.density ?: 1f) * value).toInt()
}
