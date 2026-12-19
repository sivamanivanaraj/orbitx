package com.shiva2232.orbitx.cobraapi

import java.io.DataInputStream
import java.io.DataOutputStream
import java.io.EOFException
import java.io.InputStream
import java.io.OutputStream
import java.nio.ByteBuffer
import java.nio.ByteOrder

internal data class GipPacket(
    val type: Int,
    val flags: Int = 0,
    val streamId: Int = 0,
    val sequence: Long = 0,
    val requestId: Long = 0,
    val data: ByteArray = ByteArray(0),
)

internal object GipPacketCodec {
    const val HEADER_SIZE = 40
    const val MAX_PAYLOAD = 16 * 1024 * 1024
    const val FLAG_RESPONSE = 1
    const val FLAG_ERROR = 1 shl 1
    const val FLAG_FINAL = 1 shl 3
    private const val MAGIC = 0x47495031

    fun read(input: InputStream): GipPacket {
        val stream = DataInputStream(input)
        val header = ByteArray(HEADER_SIZE)
        try {
            stream.readFully(header)
        } catch (error: EOFException) {
            throw error
        }

        val fields = ByteBuffer.wrap(header).order(ByteOrder.BIG_ENDIAN)
        require(fields.int == MAGIC) { "Invalid GIP magic." }
        require((fields.get().toInt() and 0xff) == 1) { "Unsupported GIP version." }
        require((fields.get().toInt() and 0xff) == HEADER_SIZE) {
            "Invalid GIP header size."
        }
        val type = fields.short.toInt() and 0xffff
        val flags = fields.short.toInt() and 0xffff
        require(fields.short.toInt() == 0) { "GIP reserved bits must be zero." }
        val streamId = fields.int
        val sequence = fields.long
        val requestId = fields.long
        val payloadLength = fields.int
        require(fields.int == 0) { "GIP reserved bits must be zero." }
        require(payloadLength in 0..MAX_PAYLOAD) { "GIP payload exceeds the configured limit." }

        val payload = ByteArray(payloadLength)
        stream.readFully(payload)
        return GipPacket(type, flags, streamId, sequence, requestId, payload)
    }

    fun write(
        output: OutputStream,
        packet: GipPacket,
        sequence: Long,
    ) {
        require(packet.data.size <= MAX_PAYLOAD) { "GIP payload exceeds the configured limit." }
        val header = ByteBuffer.allocate(HEADER_SIZE).order(ByteOrder.BIG_ENDIAN)
            .putInt(MAGIC)
            .put(1)
            .put(HEADER_SIZE.toByte())
            .putShort(packet.type.toShort())
            .putShort(packet.flags.toShort())
            .putShort(0)
            .putInt(packet.streamId)
            .putLong(sequence)
            .putLong(packet.requestId)
            .putInt(packet.data.size)
            .putInt(0)
            .array()

        val stream = DataOutputStream(output)
        stream.write(header)
        stream.write(packet.data)
        stream.flush()
    }
}
