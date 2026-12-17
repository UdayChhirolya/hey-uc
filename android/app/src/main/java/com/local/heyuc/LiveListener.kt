package com.local.heyuc

import android.content.Context
import android.content.Intent
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.speech.RecognitionListener
import android.speech.RecognizerIntent
import android.speech.SpeechRecognizer
import android.util.Log

/**
 * Real-time listening for one command: words appear while you speak and it ends ~0.8 s after you stop.
 * Uses Google's recognizer in Indian English (good with Hinglish); falls back to the on-device one.
 * [onFinal] gets the words, "" when nothing was said, or null when speech recognition isn't usable
 * (then the caller records audio instead). Call from the main thread.
 */
class LiveListener(
    private val context: Context,
    private val onLevel: (Float) -> Unit,
    private val onPartial: (String) -> Unit,
    private val onFinal: (String?) -> Unit,
) {
    private val main = Handler(Looper.getMainLooper())
    private var recognizer: SpeechRecognizer? = null
    private var onDevice = false
    private var done = false
    private var lastPartial = ""
    private var started = 0L
    private var firstStart = 0L
    private var retries = 0
    var active = false; private set

    companion object {
        fun available(c: Context) = SpeechRecognizer.isRecognitionAvailable(c) ||
            (Build.VERSION.SDK_INT >= 31 && SpeechRecognizer.isOnDeviceRecognitionAvailable(c))
    }

    fun start() {
        active = true
        firstStart = System.currentTimeMillis()
        WakeService.hold()
        // Give the wake-word listener a moment to let go of the microphone.
        main.postDelayed({ begin(onDevice = !SpeechRecognizer.isRecognitionAvailable(context)) }, 120)
    }

    private fun begin(onDevice: Boolean) {
        if (done) return
        this.onDevice = onDevice
        runCatching { recognizer?.destroy() }
        val r = if (onDevice && Build.VERSION.SDK_INT >= 31) SpeechRecognizer.createOnDeviceSpeechRecognizer(context)
            else SpeechRecognizer.createSpeechRecognizer(context)
        recognizer = r
        r.setRecognitionListener(listener)
        val i = Intent(RecognizerIntent.ACTION_RECOGNIZE_SPEECH)
            .putExtra(RecognizerIntent.EXTRA_LANGUAGE_MODEL, RecognizerIntent.LANGUAGE_MODEL_FREE_FORM)
            .putExtra(RecognizerIntent.EXTRA_PARTIAL_RESULTS, true)
            .putExtra(RecognizerIntent.EXTRA_MAX_RESULTS, 1)
            .putExtra(RecognizerIntent.EXTRA_SPEECH_INPUT_COMPLETE_SILENCE_LENGTH_MILLIS, 800)
            .putExtra(RecognizerIntent.EXTRA_SPEECH_INPUT_POSSIBLY_COMPLETE_SILENCE_LENGTH_MILLIS, 800)
        if (!onDevice) i.putExtra(RecognizerIntent.EXTRA_LANGUAGE, "en-IN")
        started = System.currentTimeMillis()
        runCatching { r.startListening(i) }.onFailure { finish(null) }
    }

    /** Tapped while speaking: stop now and use what was heard so far. */
    fun stopEarly() { if (!done) runCatching { recognizer?.stopListening() } }

    fun cancel() { done = true; cleanup() }

    private fun finish(text: String?) {
        if (done) return
        done = true
        Log.i("HeyUC", "Live: ${if (text == null) "unavailable" else "\"$text\""} after ${System.currentTimeMillis() - started} ms (${if (onDevice) "on-device" else "Google"})")
        cleanup()
        onFinal(text)
    }

    private fun cleanup() {
        active = false
        runCatching { recognizer?.destroy() }
        recognizer = null
        WakeService.release()
    }

    private val listener = object : RecognitionListener {
        override fun onPartialResults(b: Bundle?) {
            val t = b?.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION)?.firstOrNull()?.trim().orEmpty()
            if (t.isNotEmpty() && t != lastPartial) { lastPartial = t; onPartial(t) }
        }
        override fun onResults(b: Bundle?) {
            val t = b?.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION)?.firstOrNull()?.trim().orEmpty()
            finish(t.ifEmpty { lastPartial })
        }
        override fun onError(error: Int) {
            Log.i("HeyUC", "Live: error $error after ${System.currentTimeMillis() - started} ms, partial=\"$lastPartial\"")
            when (error) {
                SpeechRecognizer.ERROR_NO_MATCH, SpeechRecognizer.ERROR_SPEECH_TIMEOUT ->
                    // The recognizer gives up after ~1 s of silence; keep waiting up to 6 s for you to start talking.
                    if (lastPartial.isEmpty() && System.currentTimeMillis() - firstStart < 6000) begin(onDevice)
                    else finish(lastPartial)
                // No internet / language missing / busy: try the on-device recognizer once, then give up.
                SpeechRecognizer.ERROR_NETWORK, SpeechRecognizer.ERROR_NETWORK_TIMEOUT, SpeechRecognizer.ERROR_SERVER,
                12, 13, SpeechRecognizer.ERROR_RECOGNIZER_BUSY ->
                    if (!onDevice && Build.VERSION.SDK_INT >= 31 && SpeechRecognizer.isOnDeviceRecognitionAvailable(context)) {
                        Log.i("HeyUC", "Live: Google recognizer error $error, using on-device"); begin(onDevice = true)
                    } else finish(if (lastPartial.isNotEmpty()) lastPartial else null)
                else ->
                    // Busy for a moment (the wake listener was just letting go): try again shortly.
                    if (lastPartial.isEmpty() && retries++ < 3) main.postDelayed({ begin(onDevice) }, 250)
                    else finish(if (lastPartial.isNotEmpty()) lastPartial else null)
            }
        }
        override fun onRmsChanged(rmsdB: Float) { onLevel(((rmsdB + 2f) / 12f).coerceIn(0f, 1f)) }
        override fun onReadyForSpeech(params: Bundle?) {}
        override fun onBeginningOfSpeech() {}
        override fun onBufferReceived(buffer: ByteArray?) {}
        override fun onEndOfSpeech() {}
        override fun onEvent(eventType: Int, params: Bundle?) {}
    }
}
