package com.sivamaniv.aran

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.os.Build
import android.util.Log

class CobraPacketWakeReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action != ACTION_WAKE) return
        if (MainActivity.isVisible) return

        val serviceIntent = Intent(context, AranPacketService::class.java)
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                context.startForegroundService(serviceIntent)
            } else {
                context.startService(serviceIntent)
            }
        } catch (error: Exception) {
            Log.e(TAG, "Could not start Aran's packet service.", error)
        }
    }

    private companion object {
        const val TAG = "CobraPacketWakeReceiver"
        const val ACTION_WAKE = "com.sivamaniv.aran.action.COBRA_PACKET_PENDING"
    }
}
