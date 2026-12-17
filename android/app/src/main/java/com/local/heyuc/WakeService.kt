package com.local.heyuc

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.speech.RecognitionListener
import android.speech.RecognizerIntent
import android.speech.SpeechRecognizer
import android.util.Log

/**
 * "Hey UC" on the phone: listens all the time with the phone's own on-device speech recognizer
 * (free, no Gemini quota), and only wakes Hey UC when it hears "Hey UC".
 * "Hey UC" alone → the Talk panel opens and listens. "Hey UC, Mummy ko call lagao" in one go → done directly.
 * Pauses whenever Hey UC itself is using the microphone.
 */
class WakeService : Service() {
    companion object {
        @Volatile var running = false
        private var instance: WakeService? = null
        private const val CHANNEL = "wake"
        const val STOP = "com.local.heyuc.WAKE_STOP"
        private val main = Handler(Looper.getMainLooper())
        @Volatile private var holds = 0

        /** Hey UC is about to record: let go of the microphone. */
        fun hold() {
            synchronized(this) { holds++ }
            // Let go of the mic right now when we can, so Hey UC's own recording isn't silenced.
            if (Looper.myLooper() == Looper.getMainLooper()) instance?.pauseNow() else main.post { instance?.pauseNow() }
        }
        fun release() { synchronized(this) { holds = maxOf(0, holds - 1) }; main.postDelayed({ instance?.resumeSoon() }, 700) }

        private val WAKE = Regex(
            "\\b(hey|hay|hai|he|hi|ay|a|here|hear|hayy|okay|ok)\\s*(u\\s*c|you\\s*see|you\\s*c|u\\s*see|you\\s*sea|yousee|yuc|you\\s*si|yu\\s*c|uc|ucee|uci|youc|use)\\b|हे\\s*यू\\s*सी|हे\\s*यूसी"
        )

        /** null = no wake phrase; otherwise what was said after it (may be empty). */
        fun afterWake(text: String): String? {
            val m = WAKE.find(text.lowercase()) ?: return null
            return text.substring(minOf(text.length, m.range.last + 1)).trim(' ', ',', '.', '!', '?')
        }
    }

    private var recognizer: SpeechRecognizer? = null
    private var listening = false
    private var alive = false
    private var errors = 0
    /** Tried in order until one works: on-device Indian English, on-device default, Google's recognizer. */
    private var tier = 0

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == STOP) { Prefs(this).wakeOn = false; stopSelf(); return START_NOT_STICKY }
        try { startInForeground() } catch (e: Exception) { Log.w("HeyUC", "Wake: can't start: ${e.message}"); stopSelf(); return START_NOT_STICKY }
        if (!alive) {
            alive = true; running = true; instance = this
            Speaker.init(this)
            resumeSoon(200)
        }
        return START_STICKY
    }

    private fun startInForeground() {
        val nm = getSystemService(NotificationManager::class.java)
        if (Build.VERSION.SDK_INT >= 26 && nm.getNotificationChannel(CHANNEL) == null) {
            nm.createNotificationChannel(NotificationChannel(CHANNEL, "“Hey UC” wake word", NotificationManager.IMPORTANCE_MIN))
        }
        val stop = PendingIntent.getService(this, 3, Intent(this, WakeService::class.java).setAction(STOP), PendingIntent.FLAG_IMMUTABLE)
        val open = PendingIntent.getActivity(this, 4, Intent(this, MainActivity::class.java), PendingIntent.FLAG_IMMUTABLE)
        @Suppress("DEPRECATION")
        val b = if (Build.VERSION.SDK_INT >= 26) Notification.Builder(this, CHANNEL) else Notification.Builder(this)
        val n = b.setSmallIcon(R.drawable.ic_wave).setContentTitle("Say “Hey UC”").setContentText("Hey UC is ready when you call it")
            .setContentIntent(open).setOngoing(true)
            .addAction(Notification.Action.Builder(null, "Turn off", stop).build())
            .build()
        if (Build.VERSION.SDK_INT >= 30) startForeground(8, n, ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE) else startForeground(8, n)
    }

    private fun canListen() = alive && holds == 0 && !Speaker.isSpeaking && !ListenService.running &&
        !getSystemService(android.os.PowerManager::class.java).isPowerSaveMode // battery saver: rest

    private fun resumeSoon(delay: Long = 250) {
        main.removeCallbacks(startRunnable)
        main.postDelayed(startRunnable, delay)
    }

    private val startRunnable = Runnable { listen() }

    private fun pauseNow() {
        main.removeCallbacks(startRunnable)
        if (listening) { listening = false; runCatching { recognizer?.cancel() } }
    }

    private fun makeRecognizer(): SpeechRecognizer? {
        recognizer?.let { return it }
        if (tier == 0 && !(Build.VERSION.SDK_INT >= 31 && SpeechRecognizer.isOnDeviceRecognitionAvailable(this))) tier = 2
        val onDevice = tier < 2
        val r = when {
            onDevice -> SpeechRecognizer.createOnDeviceSpeechRecognizer(this)
            SpeechRecognizer.isRecognitionAvailable(this) -> SpeechRecognizer.createSpeechRecognizer(this)
            else -> null
        }
        Log.i("HeyUC", "Wake: recognizer ${if (r == null) "unavailable" else if (onDevice) "on-device" else "system"}")
        r?.setRecognitionListener(listener)
        recognizer = r
        return r
    }

    private fun listen() {
        if (!alive || listening) return
        if (!canListen()) { resumeSoon(600); return }
        val r = makeRecognizer() ?: run { resumeSoon(10_000); return }
        val i = Intent(RecognizerIntent.ACTION_RECOGNIZE_SPEECH)
            .putExtra(RecognizerIntent.EXTRA_LANGUAGE_MODEL, RecognizerIntent.LANGUAGE_MODEL_FREE_FORM)
            .apply { if (tier != 1) putExtra(RecognizerIntent.EXTRA_LANGUAGE, "en-IN") }
            .putExtra(RecognizerIntent.EXTRA_PARTIAL_RESULTS, true)
            .putExtra(RecognizerIntent.EXTRA_PREFER_OFFLINE, true)
            .putExtra(RecognizerIntent.EXTRA_MAX_RESULTS, 3)
            // Keep each session open long enough to catch "Hey UC" (the recognizer otherwise gives up after ~1 s).
            .putExtra(RecognizerIntent.EXTRA_SPEECH_INPUT_MINIMUM_LENGTH_MILLIS, 60_000)
            .putExtra(RecognizerIntent.EXTRA_SPEECH_INPUT_COMPLETE_SILENCE_LENGTH_MILLIS, 700)
            .putExtra(RecognizerIntent.EXTRA_SPEECH_INPUT_POSSIBLY_COMPLETE_SILENCE_LENGTH_MILLIS, 700)
        if (Build.VERSION.SDK_INT >= 33) {
            i.putExtra(RecognizerIntent.EXTRA_BIASING_STRINGS, arrayListOf("Hey UC", "hey you see"))
            // One long session that reports every sentence as soon as it ends.
            i.putExtra(RecognizerIntent.EXTRA_SEGMENTED_SESSION, RecognizerIntent.EXTRA_SPEECH_INPUT_MINIMUM_LENGTH_MILLIS)
        }
        listening = true
        runCatching { r.startListening(i) }.onFailure { listening = false; resetRecognizer(); resumeSoon(1500) }
    }

    private fun resetRecognizer() {
        runCatching { recognizer?.destroy() }
        recognizer = null
    }

    private fun heard(texts: List<String>) {
        val hit = texts.firstNotNullOfOrNull { t -> afterWake(t)?.let { t to it } }
        if (hit == null) { resumeSoon(100); return }
        val (all, rest) = hit
        Log.i("HeyUC", "Wake: heard \"$all\"")
        runCatching {
            val v = getSystemService(android.os.Vibrator::class.java)
            if (Build.VERSION.SDK_INT >= 29) v.vibrate(android.os.VibrationEffect.createPredefined(android.os.VibrationEffect.EFFECT_TICK))
        }
        val svc = ControlService.instance
        val command = rest.takeIf { it.split(" ").count { w -> w.isNotBlank() } >= 2 }
        if (svc != null) svc.openAssistant(command)
        else runCatching {
            startActivity(Intent(this, AssistActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                .apply { if (command != null) putExtra(AssistActivity.TEXT, command) })
        }
        // The Talk panel takes the microphone (hold/release resumes us afterwards).
        resumeSoon(2500)
    }

    private val listener = object : RecognitionListener {
        override fun onResults(results: Bundle?) {
            listening = false; errors = 0
            val texts = results?.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION).orEmpty()
            Log.i("HeyUC", "Wake heard: ${texts.firstOrNull() ?: ""}")
            heard(texts)
        }
        override fun onPartialResults(partial: Bundle?) {}
        override fun onSegmentResults(segment: Bundle) {
            val texts = segment.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION).orEmpty()
            if (texts.none { it.isNotBlank() } || Speaker.isSpeaking) return // not our own voice
            Log.i("HeyUC", "Wake heard: ${texts.first()}")
            if (texts.any { afterWake(it) != null }) {
                pauseNow()
                heard(texts)
            }
        }
        override fun onEndOfSegmentedSession() { listening = false; resumeSoon(100) }
        override fun onError(error: Int) {
            listening = false
            when (error) {
                SpeechRecognizer.ERROR_NO_MATCH, SpeechRecognizer.ERROR_SPEECH_TIMEOUT -> { Log.i("HeyUC", "Wake: quiet ($error)"); errors = 0; resumeSoon(100) }
                12, 13 -> { // language not supported / not downloaded: try the next recognizer
                    Log.i("HeyUC", "Wake: language unavailable on tier $tier")
                    tier = minOf(2, tier + 1); resetRecognizer(); resumeSoon(300)
                }
                SpeechRecognizer.ERROR_INSUFFICIENT_PERMISSIONS -> { Log.w("HeyUC", "Wake: no mic permission"); stopSelf() }
                else -> {
                    errors++
                    if (error != 5 /* client: our own cancel */) Log.w("HeyUC", "Wake: recognizer error $error")
                    resetRecognizer()
                    resumeSoon(minOf(30_000L, 500L * errors * errors))
                }
            }
        }
        override fun onReadyForSpeech(params: Bundle?) {}
        override fun onBeginningOfSpeech() {}
        override fun onRmsChanged(rmsdB: Float) {}
        override fun onBufferReceived(buffer: ByteArray?) {}
        override fun onEndOfSpeech() {}
        override fun onEvent(eventType: Int, params: Bundle?) {}
    }

    override fun onDestroy() {
        alive = false; running = false; instance = null
        main.removeCallbacks(startRunnable)
        resetRecognizer()
        super.onDestroy()
    }
}
