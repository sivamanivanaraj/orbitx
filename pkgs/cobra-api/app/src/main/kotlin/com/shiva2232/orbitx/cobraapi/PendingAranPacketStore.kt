package com.sivamaniv.cobra

import android.util.AtomicFile
import android.util.Base64
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.nio.charset.StandardCharsets

internal data class StoredAranPacket(
    val deliveryId: Long,
    val packet: GipPacket,
)

internal class PendingAranPacketStore(filesDir: File) {
    private val atomicFile = AtomicFile(File(filesDir, "pending-aran-packets.json"))

    @Synchronized
    fun read(): List<StoredAranPacket> {
        if (!atomicFile.baseFile.exists()) return emptyList()

        return atomicFile.openRead().use { input ->
            val entries = JSONArray(String(input.readBytes(), StandardCharsets.UTF_8))
            buildList(entries.length()) {
                for (index in 0 until entries.length()) {
                    val entry = entries.getJSONObject(index)
                    add(
                        StoredAranPacket(
                            deliveryId = entry.getLong("deliveryId"),
                            packet = GipPacket(
                                type = entry.getInt("type"),
                                flags = entry.getInt("flags"),
                                streamId = entry.getInt("streamId"),
                                sequence = entry.getLong("sequence"),
                                requestId = entry.getLong("requestId"),
                                data = Base64.decode(entry.getString("data"), Base64.NO_WRAP),
                            ),
                        ),
                    )
                }
            }
        }
    }

    @Synchronized
    fun write(entries: Collection<StoredAranPacket>) {
        val json = JSONArray()
        entries.forEach { entry ->
            json.put(
                JSONObject()
                    .put("deliveryId", entry.deliveryId)
                    .put("type", entry.packet.type)
                    .put("flags", entry.packet.flags)
                    .put("streamId", entry.packet.streamId)
                    .put("sequence", entry.packet.sequence)
                    .put("requestId", entry.packet.requestId)
                    .put("data", Base64.encodeToString(entry.packet.data, Base64.NO_WRAP)),
            )
        }

        val output = atomicFile.startWrite()
        try {
            output.write(json.toString().toByteArray(StandardCharsets.UTF_8))
            atomicFile.finishWrite(output)
        } catch (error: Exception) {
            atomicFile.failWrite(output)
            throw error
        }
    }
}
