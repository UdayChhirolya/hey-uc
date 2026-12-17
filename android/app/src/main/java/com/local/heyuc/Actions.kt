package com.local.heyuc

import android.Manifest
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.hardware.camera2.CameraCharacteristics
import android.hardware.camera2.CameraManager
import android.media.AudioManager
import android.net.Uri
import android.os.SystemClock
import android.provider.AlarmClock
import android.provider.CalendarContract
import android.view.KeyEvent
import java.net.HttpURLConnection
import java.net.URL
import java.net.URLEncoder
import java.text.SimpleDateFormat
import java.util.Locale

/** Carries out the steps Gemini picked. Call from a background thread (some steps use the network). */
class Actions(private val context: Context, private val prefs: Prefs) {

    /** Set by the caller: turns "listening" mode on/off. */
    var onStayAwake: ((Boolean) -> Unit)? = null

    /** Runs every step; returns a short message for the pill / screen. */
    fun run(steps: List<Step>): String {
        val said = mutableListOf<String>()
        for (s in steps) {
            val msg = try { one(s) } catch (e: Exception) { "Couldn't ${s.action.replace('_', ' ')}: ${e.message?.take(60)}" }
            if (msg.isNotEmpty()) said.add(msg)
            if (s !== steps.last()) SystemClock.sleep(350)
        }
        prefs.recent = prefs.recent + steps.joinToString(", ") { "${it.action}(${it.target.take(40)})" }
        return said.lastOrNull() ?: "Done"
    }

    private fun enc(s: String) = URLEncoder.encode(s, "UTF-8")

    private fun start(i: Intent): Boolean = try {
        context.startActivity(i.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)); true
    } catch (_: Exception) { false }

    private fun url(u: String, pkg: String? = null): Boolean {
        val i = Intent(Intent.ACTION_VIEW, Uri.parse(u))
        if (pkg != null && start(Intent(i).setPackage(pkg))) return true
        return start(i)
    }

    private fun one(s: Step): String {
        val t = s.target.trim()
        return when (s.action) {
            "open_app" -> if (openApp(t)) "Opening $t" else "Can't find the app “$t”"
            "open_url" -> { url(if (t.startsWith("http")) t else "https://$t"); "Opening page" }
            "web_search" -> {
                val q = enc(t)
                when (s.text.lowercase()) {
                    "youtube" -> url("https://www.youtube.com/results?search_query=$q", "com.google.android.youtube")
                    "amazon" -> url("https://www.amazon.in/s?k=$q")
                    "flipkart" -> url("https://www.flipkart.com/search?q=$q")
                    "wikipedia" -> url("https://en.wikipedia.org/w/index.php?search=$q")
                    "maps" -> url("https://www.google.com/maps/search/?api=1&query=$q")
                    else -> start(Intent(Intent.ACTION_WEB_SEARCH).putExtra("query", t)) || url("https://www.google.com/search?q=$q")
                }
                "Searching $t"
            }
            "youtube_play" -> {
                val id = firstYouTubeVideo(t)
                if (id != null) url("https://www.youtube.com/watch?v=$id", "com.google.android.youtube")
                else url("https://www.youtube.com/results?search_query=${enc(t)}", "com.google.android.youtube")
                "Playing $t"
            }
            "media" -> {
                val code = when (t) { "next" -> KeyEvent.KEYCODE_MEDIA_NEXT; "previous" -> KeyEvent.KEYCODE_MEDIA_PREVIOUS; else -> KeyEvent.KEYCODE_MEDIA_PLAY_PAUSE }
                val am = context.getSystemService(AudioManager::class.java)
                am.dispatchMediaKeyEvent(KeyEvent(KeyEvent.ACTION_DOWN, code))
                am.dispatchMediaKeyEvent(KeyEvent(KeyEvent.ACTION_UP, code))
                ""
            }
            "whatsapp_draft", "whatsapp_send" -> whatsapp(t, s.text, send = s.action == "whatsapp_send")
            "call" -> call(t, s.text.lowercase())
            "sms_draft" -> {
                val p = People.find(context, t, prefs.memory) ?: return "Can't find “$t” in your contacts"
                start(Intent(Intent.ACTION_SENDTO, Uri.parse("smsto:${p.number}")).putExtra("sms_body", s.text))
                "SMS to ${p.name} ready"
            }
            "compose_email" -> {
                val parts = s.text.split("\n\n", limit = 2)
                val subject = parts.getOrElse(0) { "" }.removePrefix("Subject:").trim()
                val body = parts.getOrElse(1) { "" }.trim()
                start(Intent(Intent.ACTION_SENDTO, Uri.parse("mailto:${t.substringBefore("|")}"))
                    .putExtra(Intent.EXTRA_SUBJECT, subject).putExtra(Intent.EXTRA_TEXT, body))
                "Email ready, check and send"
            }
            "set_alarm" -> {
                val (h, m) = t.split(":").map { it.trim().toIntOrNull() ?: 0 }.let { it.getOrElse(0) { 7 } to it.getOrElse(1) { 0 } }
                start(Intent(AlarmClock.ACTION_SET_ALARM).putExtra(AlarmClock.EXTRA_HOUR, h).putExtra(AlarmClock.EXTRA_MINUTES, m)
                    .putExtra(AlarmClock.EXTRA_MESSAGE, s.text.ifBlank { "Hey UC" }).putExtra(AlarmClock.EXTRA_SKIP_UI, true))
                "Alarm set for %02d:%02d".format(h, m)
            }
            "set_timer" -> {
                val secs = t.filter { it.isDigit() }.toIntOrNull() ?: 60
                start(Intent(AlarmClock.ACTION_SET_TIMER).putExtra(AlarmClock.EXTRA_LENGTH, secs)
                    .putExtra(AlarmClock.EXTRA_MESSAGE, s.text.ifBlank { "Hey UC" }).putExtra(AlarmClock.EXTRA_SKIP_UI, true))
                "Timer: ${if (secs >= 60) "${secs / 60} min" else "$secs s"}"
            }
            "add_reminder" -> {
                val i = Intent(Intent.ACTION_INSERT, CalendarContract.Events.CONTENT_URI).putExtra(CalendarContract.Events.TITLE, s.text)
                runCatching { SimpleDateFormat("yyyy-MM-dd'T'HH:mm", Locale.US).parse(t)!!.time }.getOrNull()?.let {
                    i.putExtra(CalendarContract.EXTRA_EVENT_BEGIN_TIME, it).putExtra(CalendarContract.EXTRA_EVENT_END_TIME, it + 15 * 60_000)
                }
                start(i); "Reminder ready, tap Save"
            }
            "navigate" -> {
                if (!url("google.navigation:q=${enc(t)}", "com.google.android.apps.maps")) url("https://www.google.com/maps/dir/?api=1&destination=${enc(t)}")
                "Directions to $t"
            }
            "set_volume" -> volume(t)
            "flashlight" -> torch(t != "off")
            "press_key" -> {
                val c = ControlService.instance ?: return needControl()
                if (c.global(t)) "" else "Can't do “$t”"
            }
            "click" -> {
                val c = ControlService.instance ?: return needControl()
                if (c.click(t)) "" else "Can't see “$t” on the screen"
            }
            "type_text" -> typeText(s.text)
            "paste_last" -> typeText(prefs.lastDictation)
            "read_aloud" -> {
                val text = when (t) {
                    "screen" -> ControlService.instance?.screenText(12_000) ?: return needControl()
                    "clipboard" -> clipboard()
                    else -> s.text
                }
                if (text.isBlank()) "Nothing to read" else { Speaker.speak(text); "Reading…" }
            }
            "stop_reading" -> { Speaker.stop(); "" }
            "set_language" -> { prefs.style = if (t in listOf("english", "devanagari", "polish")) t else "roman"; "Typing style: ${prefs.style}" }
            "remember" -> { prefs.memory = prefs.memory + s.text; "Got it, I'll remember" }
            "forget" -> {
                val before = prefs.memory
                prefs.memory = before.filterNot { it.contains(t, true) }
                if (before.size == prefs.memory.size) "Nothing to forget about “$t”" else "Forgotten"
            }
            "stay_awake" -> { onStayAwake?.invoke(t != "off"); if (t == "off") "Okay, bye" else "Listening · say “okay bye” to stop" }
            "answer" -> { if (prefs.speakAnswers) Speaker.speak(s.text); s.text }
            else -> ""
        }
    }

    private fun needControl() = "Turn on “Hey UC control” in Settings → Accessibility first"

    // MARK: Apps

    private fun openApp(name: String): Boolean {
        val pm = context.packageManager
        val apps = pm.queryIntentActivities(Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_LAUNCHER), 0)
        val want = squash(name.lowercase().removePrefix("google ").removeSuffix(" app"))
        if (want.isEmpty()) return false
        val pick = apps.map { info ->
            val label = squash(info.loadLabel(pm).toString().lowercase())
            info to when {
                label == want -> 100
                label.startsWith(want) || want.startsWith(label) && label.length > 3 -> 85
                label.contains(want) -> 70
                // Misheard names: "Swigy" → "Swiggy", "Insta gram" → "Instagram".
                else -> (similarity(label, want) * 100).toInt().let { if (it >= 72) it - 10 else 0 }
            }
        }.filter { it.second > 0 }.maxByOrNull { it.second }?.first ?: return false
        return start(pm.getLaunchIntentForPackage(pick.activityInfo.packageName) ?: return false)
    }

    private fun squash(s: String) = s.filter { it.isLetterOrDigit() }

    /** 1.0 = same, 0 = nothing alike (edit distance). */
    private fun similarity(a: String, b: String): Double {
        if (a.isEmpty() || b.isEmpty()) return 0.0
        val d = Array(a.length + 1) { IntArray(b.length + 1) }
        for (i in 0..a.length) d[i][0] = i
        for (j in 0..b.length) d[0][j] = j
        for (i in 1..a.length) for (j in 1..b.length) {
            d[i][j] = minOf(d[i - 1][j] + 1, d[i][j - 1] + 1, d[i - 1][j - 1] + if (a[i - 1] == b[j - 1]) 0 else 1)
        }
        return 1.0 - d[a.length][b.length].toDouble() / maxOf(a.length, b.length)
    }

    companion object {
        /** Names of the apps on the phone, so Gemini picks the exact one ("Swiggy", not "Swigy"). */
        fun appNames(context: Context): List<String> {
            val pm = context.packageManager
            return pm.queryIntentActivities(Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_LAUNCHER), 0)
                .map { it.loadLabel(pm).toString() }.distinct().sorted()
        }
    }

    // MARK: WhatsApp & calls

    private fun waNumber(n: String): String {
        var d = n.filter { it.isDigit() }
        if (d.startsWith("0")) d = d.trimStart('0')
        if (d.length == 10) d = "91$d"
        return d
    }

    private fun whatsapp(who: String, text: String, send: Boolean): String {
        val p = People.find(context, who, prefs.memory)
            ?: return if (start(context.packageManager.getLaunchIntentForPackage("com.whatsapp") ?: Intent())) "Can't find “$who” in contacts, opened WhatsApp"
                      else "Can't find “$who” in your contacts"
        val link = "https://api.whatsapp.com/send?phone=${waNumber(p.number)}" + if (text.isNotBlank()) "&text=${enc(text)}" else ""
        if (!url(link, "com.whatsapp") && !url(link, "com.whatsapp.w4b")) return "WhatsApp isn't installed"
        if (!send || text.isBlank()) return "Message for ${p.name} ready"
        val c = ControlService.instance ?: return "Message for ${p.name} ready (turn on Hey UC control to send by voice)"
        SystemClock.sleep(1200)
        c.pressWhatsAppSend { ok -> if (!ok) Speaker.speak("Send button nahi mila, aap send dabaa do.") }
        return "Sent to ${p.name}"
    }

    private fun call(who: String, how: String): String {
        val p = People.find(context, who, prefs.memory) ?: return "Can't find “$who” in your contacts"
        if (how.startsWith("whatsapp")) {
            if (!url("https://api.whatsapp.com/send?phone=${waNumber(p.number)}", "com.whatsapp")) return "WhatsApp isn't installed"
            val c = ControlService.instance ?: return "Opened ${p.name}'s chat — tap the call button"
            SystemClock.sleep(1200)
            c.pressWhatsAppCall(video = how.contains("video")) { }
            return "Calling ${p.name} on WhatsApp"
        }
        val tel = Uri.parse("tel:${p.number}")
        val canCall = context.checkSelfPermission(Manifest.permission.CALL_PHONE) == PackageManager.PERMISSION_GRANTED
        start(Intent(if (canCall) Intent.ACTION_CALL else Intent.ACTION_DIAL, tel))
        return "Calling ${p.name}"
    }

    // MARK: Phone controls

    private fun volume(t: String): String {
        val am = context.getSystemService(AudioManager::class.java)
        val max = am.getStreamMaxVolume(AudioManager.STREAM_MUSIC)
        when (t) {
            "up" -> repeat(2) { am.adjustStreamVolume(AudioManager.STREAM_MUSIC, AudioManager.ADJUST_RAISE, 0) }
            "down" -> repeat(2) { am.adjustStreamVolume(AudioManager.STREAM_MUSIC, AudioManager.ADJUST_LOWER, 0) }
            "mute" -> am.setStreamVolume(AudioManager.STREAM_MUSIC, 0, 0)
            else -> t.filter { it.isDigit() }.toIntOrNull()?.let { am.setStreamVolume(AudioManager.STREAM_MUSIC, (max * it.coerceIn(0, 100) / 100), 0) }
        }
        return "Volume ${am.getStreamVolume(AudioManager.STREAM_MUSIC) * 100 / max}%"
    }

    private fun torch(on: Boolean): String {
        val cm = context.getSystemService(CameraManager::class.java)
        val id = cm.cameraIdList.firstOrNull { cm.getCameraCharacteristics(it).get(CameraCharacteristics.FLASH_INFO_AVAILABLE) == true }
            ?: return "No flashlight"
        cm.setTorchMode(id, on)
        return if (on) "Torch on" else "Torch off"
    }

    private fun typeText(text: String): String {
        if (text.isBlank()) return ""
        if (ControlService.instance?.insert(text) == true) return ""
        context.getSystemService(ClipboardManager::class.java).setPrimaryClip(android.content.ClipData.newPlainText("Hey UC", text))
        return "Copied — paste it"
    }

    private fun clipboard(): String =
        context.getSystemService(ClipboardManager::class.java).primaryClip?.getItemAt(0)?.coerceToText(context)?.toString() ?: ""

    /** The first video of a YouTube search, so the song starts playing right away (no API key needed). */
    private fun firstYouTubeVideo(query: String): String? = try {
        val c = URL("https://www.youtube.com/results?search_query=${enc(query)}&hl=en").openConnection() as HttpURLConnection
        c.connectTimeout = 4000; c.readTimeout = 5000
        c.setRequestProperty("User-Agent", "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/130 Safari/537.36")
        c.setRequestProperty("Accept-Language", "en-IN,en;q=0.9")
        val html = c.inputStream.bufferedReader().use { it.readText() }
        Regex("\"videoRenderer\":\\{\"videoId\":\"([\\w-]{11})\"").find(html)?.groupValues?.get(1)
            ?: Regex("\"videoId\":\"([\\w-]{11})\"").find(html)?.groupValues?.get(1)
    } catch (_: Exception) { null }
}
