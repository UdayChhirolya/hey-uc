package com.local.heyuc

import android.content.Context
import android.content.SharedPreferences

/** Everything the user sets up: API keys, writing style, names, things Hey UC was taught. Stored only on the phone. */
class Prefs(context: Context) {
    private val p: SharedPreferences = context.applicationContext.getSharedPreferences("heyuc", Context.MODE_PRIVATE)

    var geminiKey: String
        get() = p.getString("geminiKey", "")!!.trim()
        set(v) = p.edit().putString("geminiKey", v.trim()).apply()

    /** Optional backup (Groq Whisper) when Gemini is busy. */
    var groqKey: String
        get() = p.getString("groqKey", "")!!.trim()
        set(v) = p.edit().putString("groqKey", v.trim()).apply()

    /** "roman" (Hinglish in English letters), "devanagari" or "english". */
    var style: String
        get() = p.getString("style", "roman")!!
        set(v) = p.edit().putString("style", v).apply()

    /** Names / words to spell exactly, comma separated. */
    var dictionary: String
        get() = p.getString("dictionary", "")!!
        set(v) = p.edit().putString("dictionary", v).apply()

    /** Speak answers out loud. */
    var speakAnswers: Boolean
        get() = p.getBoolean("speakAnswers", true)
        set(v) = p.edit().putBoolean("speakAnswers", v).apply()

    var memory: List<String>
        get() = p.getString("memory", "")!!.split("\n").filter { it.isNotBlank() }
        set(v) = p.edit().putString("memory", v.joinToString("\n")).apply()

    var lastDictation: String
        get() = p.getString("lastDictation", "")!!
        set(v) = p.edit().putString("lastDictation", v).apply()

    var recent: List<String>
        get() = p.getString("recent", "")!!.split("\n").filter { it.isNotBlank() }
        set(v) = p.edit().putString("recent", v.takeLast(4).joinToString("\n")).apply()

    /** Where the floating button sits: right or left edge, and how far down (0..1). */
    var bubbleRight: Boolean
        get() = p.getBoolean("bubbleRight", true)
        set(v) = p.edit().putBoolean("bubbleRight", v).apply()
    var bubbleY: Float
        get() = p.getFloat("bubbleY", 0.38f)
        set(v) = p.edit().putFloat("bubbleY", v).apply()
    var bubbleOn: Boolean
        get() = p.getBoolean("bubbleOn", true)
        set(v) = p.edit().putBoolean("bubbleOn", v).apply()

    /** Floating mic: on the edge all the time (tap = command), not only while typing. */
    var bubbleAlways: Boolean
        get() = p.getBoolean("bubbleAlways", true)
        set(v) = p.edit().putBoolean("bubbleAlways", v).apply()

    /** Listen for "Hey UC" all the time. */
    var wakeOn: Boolean
        get() = p.getBoolean("wakeOn", false)
        set(v) = p.edit().putBoolean("wakeOn", v).apply()

    val dictionaryList: List<String> get() = dictionary.split(",").map { it.trim() }.filter { it.isNotEmpty() }
}
