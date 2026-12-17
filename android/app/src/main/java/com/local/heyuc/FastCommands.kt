package com.local.heyuc

/**
 * Simple commands understood right on the phone, with no trip to Gemini (instant):
 * torch, volume, back / home / lock / screenshot, scroll, music controls, "X kholo".
 * Anything longer or less clear goes to Gemini as before.
 */
object FastCommands {
    private fun has(t: String, vararg words: String) = words.any { Regex("(^|\\s)$it(\\s|$)").containsMatchIn(t) }

    fun parse(said: String): List<Step>? {
        val t = " " + said.lowercase().replace(Regex("[^\\p{L}\\p{N} ]"), " ").replace(Regex("\\s+"), " ").trim() + " "
        val words = t.trim().split(" ").filter { it.isNotEmpty() }
        if (words.isEmpty() || words.size > 7) return null
        // Two things at once ("kholo aur message karo") → let Gemini plan it.
        if (has(t, "and", "aur", "then", "phir", "uske baad")) return null
        val off = has(t, "off", "band", "bandh", "bujha", "bujhao", "bujha do", "stop", "turn off")

        if (has(t, "torch", "flashlight", "flash light", "flash")) return listOf(Step("flashlight", if (off) "off" else "on", ""))

        if (has(t, "volume", "awaaz", "aawaz", "awaz", "sound")) {
            return when {
                has(t, "mute", "silent", "band") -> listOf(Step("set_volume", "mute", ""))
                has(t, "up", "badhao", "badha", "badha do", "tez", "zyada", "jyada", "increase", "louder", "full") -> listOf(Step("set_volume", if (has(t, "full")) "100" else "up", ""))
                has(t, "down", "kam", "kam karo", "dheere", "dheema", "low", "decrease", "lower") -> listOf(Step("set_volume", "down", ""))
                else -> null
            }
        }
        if (has(t, "screenshot", "screen shot")) return listOf(Step("press_key", "screenshot", ""))
        if (words.size <= 4 && has(t, "lock", "lock karo", "lock kar do") && !has(t, "unlock")) return listOf(Step("press_key", "lock_screen", ""))
        if (words.size <= 3 && has(t, "back", "go back", "peeche", "piche", "wapas", "vapas")) return listOf(Step("press_key", "back", ""))
        if (words.size <= 3 && has(t, "home", "home screen")) return listOf(Step("press_key", "home", ""))
        if (words.size <= 3 && has(t, "notifications", "notification")) return listOf(Step("press_key", "notifications", ""))
        if (words.size <= 4 && has(t, "scroll down", "neeche", "niche")) return listOf(Step("press_key", "scroll_down", ""))
        if (words.size <= 4 && has(t, "scroll up", "upar", "oopar")) return listOf(Step("press_key", "scroll_up", ""))
        if (words.size <= 4 && has(t, "next song", "agla gaana", "agla song", "next")) return listOf(Step("media", "next", ""))
        if (words.size <= 4 && has(t, "previous song", "pichla gaana", "pichla song", "previous")) return listOf(Step("media", "previous", ""))
        if (words.size <= 4 && has(t, "pause", "gaana roko", "song roko", "music roko", "resume", "gaana chalao")) return listOf(Step("media", "play_pause", ""))
        if (words.size <= 2 && has(t, "bas", "chup", "stop reading")) return listOf(Step("stop_reading", "", ""))

        // "open WhatsApp", "Instagram kholo", "camera open karo"
        val open = Regex("^ (open|launch|start|khol|kholo|khol do) (.+?) $").find(t)?.groupValues?.get(2)
            ?: Regex("^ (.+?) (open karo|open kar do|open|kholo|khol do|khol|chalu karo|launch karo|start karo) $").find(t)?.groupValues?.get(1)
        if (open != null) {
            val app = open.removeSuffix(" app").removePrefix("the ").trim()
            if (app.isNotEmpty() && app.split(" ").size <= 3) return listOf(Step("open_app", app, ""))
        }
        return null
    }
}
