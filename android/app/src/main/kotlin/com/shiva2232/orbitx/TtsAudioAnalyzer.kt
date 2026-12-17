package com.shiva2232.orbitx

import android.media.AudioFormat
import android.speech.tts.UtteranceProgressListener
import java.nio.ByteBuffer
import java.nio.ByteOrder
import kotlin.math.sqrt

class TtsAudioAnalyzer(
    private val onAmplitude: (String?, Float) -> Unit,
    private val onUtteranceStart: (String?) -> Unit,
    private val onWordRange: (String?, Int, Int) -> Unit,
    private val onUtteranceDone: (String?) -> Unit,
    private val onUtteranceError: (String?, String) -> Unit,
    private val onUtteranceStopped: (String?) -> Unit,
) {
    private var audioFormat = AudioFormat.ENCODING_PCM_16BIT
    private var envelope = 0f

    val listener = object : UtteranceProgressListener() {
        override fun onBeginSynthesis(
            utteranceId: String?,
            sampleRateInHz: Int,
            audioFormat: Int,
            channelCount: Int,
        ) {
            this@TtsAudioAnalyzer.audioFormat = audioFormat
        }

        override fun onStart(utteranceId: String?) {
            onUtteranceStart(utteranceId)
        }

        override fun onRangeStart(
            utteranceId: String?,
            start: Int,
            end: Int,
            frame: Int,
        ) {
            onWordRange(utteranceId, start, end)
        }

        override fun onAudioAvailable(utteranceId: String?, audio: ByteArray?) {
            if (audio == null) return
            onAmplitude(utteranceId, smooth(calculateRms(audio, audioFormat)))
        }

        override fun onDone(utteranceId: String?) {
            resetAmplitude(utteranceId)
            onUtteranceDone(utteranceId)
        }

        override fun onError(utteranceId: String?) {
            resetAmplitude(utteranceId)
            onUtteranceError(utteranceId, "Android text-to-speech failed.")
        }

        override fun onError(utteranceId: String?, errorCode: Int) {
            resetAmplitude(utteranceId)
            onUtteranceError(utteranceId, "Android text-to-speech failed ($errorCode).")
        }

        override fun onStop(utteranceId: String?, interrupted: Boolean) {
            resetAmplitude(utteranceId)
            onUtteranceStopped(utteranceId)
        }
    }

    private fun smooth(value: Float): Float {
        val coefficient = if (value > envelope) 0.65f else 0.18f
        envelope += (value - envelope) * coefficient
        return envelope.coerceIn(0f, 1f)
    }

    private fun resetAmplitude(utteranceId: String?) {
        envelope = 0f
        onAmplitude(utteranceId, 0f)
    }

    private fun calculateRms(audio: ByteArray, format: Int): Float {
        var sum = 0.0
        var count = 0

        when (format) {
            AudioFormat.ENCODING_PCM_16BIT -> {
                var index = 0
                while (index + 1 < audio.size) {
                    val sample = (
                        (audio[index].toInt() and 0xFF) or
                            (audio[index + 1].toInt() shl 8)
                        ).toShort()
                    val normalized = sample / 32768.0
                    sum += normalized * normalized
                    count++
                    index += 2
                }
            }

            AudioFormat.ENCODING_PCM_FLOAT -> {
                val buffer = ByteBuffer.wrap(audio).order(ByteOrder.LITTLE_ENDIAN)
                while (buffer.remaining() >= 4) {
                    val sample = buffer.float.toDouble().coerceIn(-1.0, 1.0)
                    sum += sample * sample
                    count++
                }
            }

            AudioFormat.ENCODING_PCM_8BIT -> {
                for (byte in audio) {
                    val normalized = ((byte.toInt() and 0xFF) - 128) / 128.0
                    sum += normalized * normalized
                    count++
                }
            }
        }

        if (count == 0) return 0f
        return sqrt(sum / count).toFloat().coerceIn(0f, 1f)
    }
}
