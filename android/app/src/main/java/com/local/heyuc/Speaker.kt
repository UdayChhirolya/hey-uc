package com.local.heyuc

import android.content.Context
import android.speech.tts.TextToSpeech
import android.speech.tts.UtteranceProgressListener
import android.speech.tts.Voice
import java.util.Locale

/** Reads text aloud in the clearest Indian-English / Hindi voice installed on the phone. */
object Speaker {
    private var tts: TextToSpeech? = null
    private var ready = false
    private val pending = mutableListOf<String>()
    var onDone: (() -> Unit)? = null

    fun init(context: Context) {
        if (tts != null) return
        tts = TextToSpeech(context.applicationContext) { status ->
            ready = status == TextToSpeech.SUCCESS
            if (!ready) return@TextToSpeech
            val t = tts!!
            pickVoice(t)
            t.setSpeechRate(1.0f)
            t.setOnUtteranceProgressListener(object : UtteranceProgressListener() {
                override fun onStart(id: String?) {}
                override fun onDone(id: String?) { if (id == "last") onDone?.invoke() }
                @Deprecated("Deprecated in Java") override fun onError(id: String?) {}
            })
            val queued = pending.toList(); pending.clear()
            queued.forEach { speak(it) }
        }
    }

    /** Best voice: Indian English (understands Hinglish words), high quality, preferably male; else Hindi; else default. */
    private fun pickVoice(t: TextToSpeech) {
        val voices: Set<Voice> = try { t.voices ?: emptySet() } catch (_: Exception) { emptySet() }
        fun score(v: Voice): Int {
            var s = 0
            val loc = v.locale
            if (loc.language == "en" && loc.country == "IN") s += 100
            else if (loc.language == "hi") s += 80
            else if (loc.language == "en") s += 20
            else return -1
            if (v.features?.contains("notInstalled") == true) return -1
            s += v.quality / 10
            if (!v.isNetworkConnectionRequired) s += 5
            if (v.name.contains("male", true) && !v.name.contains("female", true)) s += 3
            return s
        }
        val best = voices.maxByOrNull { score(it) }
        if (best != null && score(best) > 0) t.voice = best else t.language = Locale("en", "IN")
    }

    fun speak(text: String) {
        val t = tts
        if (t == null || !ready) { pending.add(text); return }
        val clean = text.replace(Regex("[*#`_>|]"), " ").replace(Regex("\\s+"), " ").trim()
        if (clean.isEmpty()) return
        // Long texts: speak in sentence-sized pieces (the engine has an input limit).
        val max = minOf(3000, TextToSpeech.getMaxSpeechInputLength() - 10)
        val chunks = mutableListOf<String>()
        var cur = StringBuilder()
        for (s in clean.split(Regex("(?<=[.!?।])\\s+"))) {
            if (cur.length + s.length + 1 > max && cur.isNotEmpty()) { chunks.add(cur.toString()); cur = StringBuilder() }
            cur.append(s.take(max)).append(' ')
        }
        if (cur.isNotBlank()) chunks.add(cur.toString())
        t.stop()
        chunks.forEachIndexed { i, c ->
            t.speak(c, TextToSpeech.QUEUE_ADD, null, if (i == chunks.lastIndex) "last" else "p$i")
        }
    }

    fun stop() { tts?.stop() }
    val isSpeaking get() = tts?.isSpeaking == true
}
