package com.sivamaniv.aran

import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Bitmap
import android.graphics.Canvas
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.util.LruCache
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream
import java.util.Locale
import java.util.concurrent.Executors

class InstalledAppsBridge(private val context: Context) {
    private lateinit var channel: MethodChannel
    private val executor = Executors.newSingleThreadExecutor()
    private val mainHandler = Handler(Looper.getMainLooper())
    private val iconCache = object : LruCache<String, ByteArray>(ICON_CACHE_BYTES) {
        override fun sizeOf(key: String, value: ByteArray): Int = value.size
    }

    fun attachTo(messenger: BinaryMessenger) {
        channel = MethodChannel(messenger, CHANNEL)
        channel.setMethodCallHandler(::handleMethodCall)
    }

    fun dispose() {
        channel.setMethodCallHandler(null)
        executor.shutdownNow()
    }

    private fun handleMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "getApps" -> runInBackground(result, ::getApps)
            "isInstalled" -> {
                val packageName = call.argument<String>("packageName")
                if (packageName.isNullOrBlank()) {
                    result.error("INVALID_ARGUMENT", "packageName is required", null)
                } else {
                    runInBackground(result) { isInstalled(packageName) }
                }
            }
            "getIcon" -> {
                val packageName = call.argument<String>("packageName")
                if (packageName.isNullOrBlank()) {
                    result.error("INVALID_ARGUMENT", "packageName is required", null)
                } else {
                    runInBackground(result) { getIcon(packageName) }
                }
            }
            "launch" -> {
                val packageName = call.argument<String>("packageName")
                if (packageName.isNullOrBlank()) {
                    result.error("INVALID_ARGUMENT", "packageName is required", null)
                } else {
                    launchApp(packageName, result)
                }
            }
            "uninstall" -> {
                val packageName = call.argument<String>("packageName")
                if (packageName.isNullOrBlank()) {
                    result.error("INVALID_ARGUMENT", "packageName is required", null)
                } else {
                    uninstallApp(packageName, result)
                }
            }
            else -> result.notImplemented()
        }
    }

    private fun getApps(): List<Map<String, String>> {
        val packageManager = context.packageManager
        val launcherIntent = Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_LAUNCHER)
        val launchableActivities = packageManager.queryIntentActivities(launcherIntent, 0)
        return launchableActivities
            .asSequence()
            .mapNotNull { it.activityInfo?.applicationInfo }
            .distinctBy { it.packageName }
            .mapNotNull { applicationInfo ->
                val packageInfo = try {
                    packageManager.getPackageInfo(applicationInfo.packageName, 0)
                } catch (_: PackageManager.NameNotFoundException) {
                    return@mapNotNull null
                }
                mapOf(
                    "name" to packageManager.getApplicationLabel(applicationInfo).toString(),
                    "packageName" to applicationInfo.packageName,
                    "versionName" to (packageInfo.versionName ?: ""),
                )
            }
            .sortedBy { it.getValue("name").lowercase(Locale.ROOT) }
            .toList()
    }

    private fun isInstalled(packageName: String): Boolean {
        return try {
            context.packageManager.getPackageInfo(packageName, 0)
            true
        } catch (_: PackageManager.NameNotFoundException) {
            false
        }
    }

    private fun getIcon(packageName: String): ByteArray {
        synchronized(iconCache) {
            iconCache.get(packageName)?.let { return it }
        }

        val drawable = context.packageManager.getApplicationIcon(packageName)
        val density = context.resources.displayMetrics.density
        val size = (48 * density).toInt().coerceAtLeast(1)
        val bitmap = Bitmap.createBitmap(size, size, Bitmap.Config.ARGB_8888)
        try {
            val canvas = Canvas(bitmap)
            drawable.setBounds(0, 0, size, size)
            drawable.draw(canvas)
            val output = ByteArrayOutputStream()
            check(bitmap.compress(Bitmap.CompressFormat.PNG, 100, output)) {
                "Could not encode app icon for $packageName"
            }
            val bytes = output.toByteArray()
            synchronized(iconCache) { iconCache.put(packageName, bytes) }
            return bytes
        } finally {
            bitmap.recycle()
        }
    }

    private fun launchApp(packageName: String, result: MethodChannel.Result) {
        try {
            val launchIntent = context.packageManager.getLaunchIntentForPackage(packageName)
            if (launchIntent == null) {
                result.success(false)
                return
            }
            context.startActivity(launchIntent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
            result.success(true)
        } catch (error: Exception) {
            result.error("APP_LAUNCH_FAILED", error.message, null)
        }
    }

    private fun uninstallApp(packageName: String, result: MethodChannel.Result) {
        try {
            val uninstallIntent = Intent(
                Intent.ACTION_DELETE,
                Uri.parse("package:$packageName"),
            ).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            context.startActivity(uninstallIntent)
            result.success(true)
        } catch (error: Exception) {
            result.error("APP_UNINSTALL_FAILED", error.message, null)
        }
    }

    private fun <T> runInBackground(result: MethodChannel.Result, block: () -> T) {
        executor.execute {
            try {
                val value = block()
                mainHandler.post { result.success(value) }
            } catch (error: Exception) {
                mainHandler.post {
                    result.error("INSTALLED_APPS_FAILED", error.message, null)
                }
            }
        }
    }

    companion object {
        private const val CHANNEL = "orbitx/installed_apps"
        private const val ICON_CACHE_BYTES = 2 * 1024 * 1024
    }
}
