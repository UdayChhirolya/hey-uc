package com.local.heyuc

import android.content.Context
import android.content.Intent
import android.os.Build

/** One spoken command: audio → Gemini → steps → done. Shared by the assistant screen and listening mode. */
object Commander {

    /** "okay bye", "ok bye", "ओके बाय" — the only words that end listening mode. */
    fun isOkayBye(heard: String): Boolean {
        val w = heard.lowercase().split(Regex("[^\\p{L}\\p{N}]+")).filter { it.isNotEmpty() }
        val oks = setOf("okay", "ok", "okey", "okk", "k", "ओके", "ओक")
        val byes = setOf("bye", "by", "bai", "बाय", "बाई")
        return w.zipWithNext().any { (a, b) -> a in oks && b in byes } || w.contains("okbye") || w.contains("okaybye")
    }

    class Outcome(val heard: String, val message: String, val isAnswer: Boolean, val ignored: Boolean)

    /** Blocking: call from a background thread. [text] = already-recognized words instead of audio. */
    fun handle(context: Context, wav: ByteArray?, stayOn: Boolean, text: String? = null): Outcome {
        val prefs = Prefs(context)
        // Simple commands run instantly on the phone, no Gemini round trip.
        if (text != null) FastCommands.parse(text)?.let { steps ->
            val actions = Actions(context, prefs)
            val msg = actions.run(steps)
            android.util.Log.i("HeyUC", "Fast command \"$text\" → ${steps.joinToString { "${it.action}(${it.target})" }}: $msg")
            if (!msg.startsWith("Can't")) return Outcome(text, msg, false, false)
        }
        val screen = ControlService.instance?.screenText(2500)
        val t0 = System.currentTimeMillis()
        val result = if (text != null) AI(prefs).commandText(text, screen, Actions.appNames(context))
            else AI(prefs).command(wav!!, screen, stayOn, Actions.appNames(context))
        android.util.Log.i("HeyUC", "Command (${text ?: "${(wav?.size ?: 0) / 32000.0}s audio"}) in ${System.currentTimeMillis() - t0} ms: heard=\"${result.heard}\" → " +
            result.steps.joinToString { "${it.action}(${it.target.take(40)})" })
        if (result.steps.isEmpty()) {
            return Outcome(result.heard, if (stayOn) "" else "Didn't catch a command", false, ignored = stayOn)
        }
        // In listening mode, only "okay bye" may switch it off (not a song, not "bas").
        val steps = result.steps.filter { !(it.action == "stay_awake" && it.target == "off" && stayOn && !isOkayBye(result.heard)) }
        if (steps.isEmpty()) return Outcome(result.heard, "", false, ignored = true)
        val actions = Actions(context, prefs)
        actions.onStayAwake = { on -> setListening(context, on) }
        val msg = actions.run(steps)
        android.util.Log.i("HeyUC", "Result: $msg")
        return Outcome(result.heard, msg, steps.any { it.action == "answer" }, false)
    }

    /** "Hey UC" wake word: always listening on the phone (on-device speech recognition). */
    fun setWake(context: Context, on: Boolean) {
        val i = Intent(context, WakeService::class.java)
        runCatching {
            if (on) { if (Build.VERSION.SDK_INT >= 26) context.startForegroundService(i) else context.startService(i) }
            else context.stopService(i)
        }.onFailure { android.util.Log.w("HeyUC", "Wake service: ${it.message}") }
    }

    fun setListening(context: Context, on: Boolean) {
        val i = Intent(context, ListenService::class.java)
        if (on) {
            if (Build.VERSION.SDK_INT >= 26) context.startForegroundService(i) else context.startService(i)
        } else context.stopService(i)
    }
}
