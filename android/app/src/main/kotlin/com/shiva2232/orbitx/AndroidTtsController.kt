package com.shiva2232.orbitx

import android.content.Context
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.speech.tts.TextToSpeech
import java.util.ArrayDeque
import java.util.Locale

class AndroidTtsController(
    context: Context,
    private val emitEvent: (Map<String, Any?>) -> Unit,
) {
    private companion object {
        const val MAX_OUTSTANDING_UTTERANCES = 32
    }

    private data class Utterance(val id: String, val text: String)

    private val mainHandler = Handler(Looper.getMainLooper())
    private val pending = ArrayDeque<Utterance>()
    private val outstanding = linkedMapOf<String, Unit>()
    private var engine: TextToSpeech? = null
    private var initialized = false
    private var disposed = false
    private var activeUtteranceId: String? = null

    private val analyzer = TtsAudioAnalyzer(
        onAmplitude = { id, value ->
            emit("amplitude", id, mapOf("value" to value))
        },
        onUtteranceStart = { id ->
            runOnMain {
                if (id != null && id in outstanding) {
                    activeUtteranceId = id
                    emit("start", id)
                }
            }
        },
        onWordRange = { id, start, end ->
            emit("word", id, mapOf("start" to start, "end" to end))
        },
        onUtteranceDone = { id ->
            runOnMain {
                if (id != null && outstanding.remove(id) != null) {
                    if (activeUtteranceId == id) activeUtteranceId = null
                    emit("done", id)
                }
            }
        },
        onUtteranceError = { id, message ->
            runOnMain {
                if (id != null && outstanding.remove(id) != null) {
                    if (activeUtteranceId == id) activeUtteranceId = null
                    emit("error", id, mapOf("message" to message))
                }
            }
        },
        onUtteranceStopped = { id ->
            runOnMain {
                if (id != null && outstanding.remove(id) != null) {
                    if (activeUtteranceId == id) activeUtteranceId = null
                    emit("stopped", id)
                }
            }
        },
    )

    init {
        engine = TextToSpeech(context.applicationContext) { status ->
            mainHandler.post {
                if (disposed) return@post
                if (status != TextToSpeech.SUCCESS) {
                    failPending("Could not initialize Android text-to-speech.")
                    return@post
                }

                val tts = engine ?: return@post
                tts.setLanguage(Locale.getDefault())
                tts.setOnUtteranceProgressListener(analyzer.listener)
                initialized = true
                while (pending.isNotEmpty()) {
                    speakNow(pending.removeFirst())
                }
            }
        }
    }

    fun speak(text: String, utteranceId: String) {
        mainHandler.post {
            if (disposed) {
                emit("error", utteranceId, mapOf("message" to "TTS is shutting down."))
                return@post
            }
            val cleanedText = text.trim()
            if (cleanedText.isEmpty()) {
                emit("error", utteranceId, mapOf("message" to "TTS text is empty."))
                return@post
            }
            if (outstanding.size >= MAX_OUTSTANDING_UTTERANCES) {
                emit("error", utteranceId, mapOf("message" to "TTS request queue is full."))
                return@post
            }

            val utterance = Utterance(utteranceId, cleanedText)
            outstanding[utteranceId] = Unit
            if (initialized) {
                speakNow(utterance)
            } else {
                pending.addLast(utterance)
            }
        }
    }

    fun stop() {
        mainHandler.post {
            pending.clear()
            val stoppedIds = outstanding.keys.toList()
            outstanding.clear()
            activeUtteranceId = null
            engine?.stop()
            stoppedIds.forEach { id ->
                emit("stopped", id)
            }
        }
    }

    fun dispose() {
        if (Looper.myLooper() != Looper.getMainLooper()) {
            mainHandler.post { dispose() }
            return
        }
        if (disposed) return
        disposed = true
        pending.clear()
        outstanding.clear()
        engine?.stop()
        engine?.shutdown()
        engine = null
    }

    private fun speakNow(utterance: Utterance) {
        val result = engine?.speak(
            utterance.text,
            TextToSpeech.QUEUE_ADD,
            Bundle(),
            utterance.id,
        )
        if (result != TextToSpeech.SUCCESS) {
            outstanding.remove(utterance.id)
            emit(
                "error",
                utterance.id,
                mapOf("message" to "Android text-to-speech rejected the utterance."),
            )
        }
    }

    private fun failPending(message: String) {
        pending.clear()
        outstanding.keys.toList().forEach { id ->
            emit("error", id, mapOf("message" to message))
        }
        outstanding.clear()
    }

    private fun emit(
        type: String,
        utteranceId: String?,
        fields: Map<String, Any?> = emptyMap(),
    ) {
        if (utteranceId == null) return
        val event = mutableMapOf<String, Any?>(
            "type" to type,
            "utteranceId" to utteranceId,
        )
        event.putAll(fields)
        val deliver = {
            if (!disposed) emitEvent(event)
        }
        if (Looper.myLooper() == Looper.getMainLooper()) {
            deliver()
        } else {
            mainHandler.post { deliver() }
        }
    }

    private fun runOnMain(action: () -> Unit) {
        if (Looper.myLooper() == Looper.getMainLooper()) {
            action()
        } else {
            mainHandler.post { action() }
        }
    }
}
