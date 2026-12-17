package com.local.heyuc

import android.Manifest
import android.app.Activity
import android.app.AlertDialog
import android.app.StatusBarManager
import android.content.ComponentName
import android.content.Intent
import android.content.pm.PackageManager
import android.content.res.ColorStateList
import android.graphics.Color
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.graphics.drawable.Icon
import android.graphics.drawable.RippleDrawable
import android.os.Build
import android.os.Bundle
import android.provider.Settings
import android.text.InputType
import android.view.Gravity
import android.view.View
import android.widget.EditText
import android.widget.FrameLayout
import android.widget.ImageView
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.Switch
import android.widget.TextView
import android.widget.Toast

/**
 * Home: laid out like the phone's own Settings app. A large title, one "Talk" card,
 * then grouped rows. Colours follow the wallpaper and light/dark mode.
 */
class MainActivity : Activity() {
    private lateinit var prefs: Prefs
    private lateinit var c: Palette
    private lateinit var content: LinearLayout

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        prefs = Prefs(this)
        c = Palette(this)
        Speaker.init(this)
        content = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(16), dp(8), dp(16), dp(40))
        }
        setContentView(ScrollView(this).apply {
            setBackgroundColor(c.bg); isFillViewport = true; clipToPadding = false
            addView(content); Ui.padForSystemBars(this)
        })
        if (missingPermissions().isNotEmpty()) requestPermissions(missingPermissions().toTypedArray(), 1)
    }

    override fun onResume() {
        super.onResume()
        if (prefs.wakeOn && !WakeService.running && checkSelfPermission(Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED) Commander.setWake(this, true)
        render()
    }

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, grantResults: IntArray) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        render()
    }

    private fun missingPermissions(): List<String> {
        val want = mutableListOf(Manifest.permission.RECORD_AUDIO, Manifest.permission.READ_CONTACTS, Manifest.permission.CALL_PHONE)
        if (Build.VERSION.SDK_INT >= 33) want.add(Manifest.permission.POST_NOTIFICATIONS)
        return want.filter { checkSelfPermission(it) != PackageManager.PERMISSION_GRANTED }
    }

    // MARK: Building blocks

    private fun dp(v: Number) = Ui.dp(this, v)

    private fun label(s: CharSequence, size: Float, color: Int, medium: Boolean = false) = TextView(this).apply {
        text = s; textSize = size; setTextColor(color)
        typeface = Typeface.create(if (medium) "sans-serif-medium" else "sans-serif", Typeface.NORMAL)
        setLineSpacing(0f, 1.1f)
    }

    private fun shape(color: Int, top: Float, bottom: Float) = GradientDrawable().apply {
        setColor(color)
        cornerRadii = floatArrayOf(top, top, top, top, bottom, bottom, bottom, bottom)
    }

    private fun alpha(color: Int, a: Int) = (color and 0x00FFFFFF) or (a shl 24)

    private fun pressable(color: Int, top: Float, bottom: Float, ripple: Int = c.ink) =
        RippleDrawable(ColorStateList.valueOf(alpha(ripple, 0x1F)), shape(color, top, bottom), shape(Color.BLACK, top, bottom))

    private fun header(text: String) {
        content.addView(label(text, 14f, c.accent, medium = true).apply { setPadding(dp(16), dp(28), dp(16), dp(10)) })
    }

    /** A row in a group. Android 16 style: separate segments, big outer corners, small inner corners. */
    private class Row(val icon: Int, val title: String, val summary: String?, val end: View? = null, val chevron: Boolean = false,
                      val tint: Int? = null, val onClick: (() -> Unit)? = null)

    private fun group(vararg rows: Row) {
        val big = dp(24).toFloat(); val small = dp(4).toFloat()
        rows.forEachIndexed { i, r ->
            val top = if (i == 0) big else small
            val bottom = if (i == rows.lastIndex) big else small
            val v = LinearLayout(this).apply {
                orientation = LinearLayout.HORIZONTAL; gravity = Gravity.CENTER_VERTICAL
                minimumHeight = dp(72)
                setPadding(dp(16), dp(14), dp(16), dp(14))
                background = if (r.onClick != null) pressable(c.surface, top, bottom) else shape(c.surface, top, bottom)
                if (r.onClick != null) setOnClickListener { r.onClick.invoke() }
            }
            val ic = ImageView(this).apply {
                setImageResource(r.icon)
                imageTintList = ColorStateList.valueOf(r.tint ?: c.onContainer)
                background = GradientDrawable().apply { shape = GradientDrawable.OVAL; setColor(if (r.tint != null) alpha(r.tint, 0x24) else c.container) }
                setPadding(dp(9), dp(9), dp(9), dp(9))
            }
            v.addView(ic, LinearLayout.LayoutParams(dp(40), dp(40)).apply { rightMargin = dp(16) })
            val t = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
            t.addView(label(r.title, 17f, c.ink))
            if (!r.summary.isNullOrEmpty()) t.addView(label(r.summary, 14f, c.sub).apply { setPadding(0, dp(2), 0, 0) })
            v.addView(t, LinearLayout.LayoutParams(0, -2, 1f))
            r.end?.let { v.addView(it, LinearLayout.LayoutParams(-2, -2).apply { leftMargin = dp(12) }) }
            if (r.chevron) v.addView(ImageView(this).apply {
                setImageResource(R.drawable.ic_chevron); imageTintList = ColorStateList.valueOf(c.sub)
            }, LinearLayout.LayoutParams(dp(20), dp(20)).apply { leftMargin = dp(12) })
            content.addView(v, LinearLayout.LayoutParams(-1, -2).apply { if (i > 0) topMargin = dp(2) })
        }
    }

    /** A switch row toggles from anywhere on the row, like Settings. */
    private fun switchRow(icon: Int, title: String, summary: String, on: Boolean, set: (Boolean) -> Unit): Row {
        val sw = Switch(this).apply { isChecked = on; setOnCheckedChangeListener { _, v -> set(v) } }
        return Row(icon, title, summary, end = sw, onClick = { sw.isChecked = !sw.isChecked })
    }

    // MARK: Screen

    private fun render() {
        content.removeAllViews()
        val keyOk = prefs.geminiKey.isNotEmpty()
        val permsOk = missingPermissions().none { it == Manifest.permission.RECORD_AUDIO || it == Manifest.permission.READ_CONTACTS }
        val controlOn = ControlService.isOn
        val left = listOf(keyOk, permsOk, controlOn).count { !it }

        // Large title + status line
        content.addView(label("Hey UC", 36f, c.ink).apply { setPadding(dp(16), dp(36), dp(16), 0) })
        val status = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL; gravity = Gravity.CENTER_VERTICAL; setPadding(dp(16), dp(6), dp(16), dp(20)) }
        status.addView(View(this).apply {
            background = GradientDrawable().apply { shape = GradientDrawable.OVAL; setColor(if (left == 0) c.good else c.warn) }
        }, LinearLayout.LayoutParams(dp(8), dp(8)).apply { rightMargin = dp(8) })
        status.addView(label(when {
            left == 0 && ListenService.running -> "Listening · say “okay bye” to stop"
            left == 0 -> "Ready · tap the edge mic in any app to type"
            left == 1 -> "1 step left to finish setup"
            else -> "$left steps left to finish setup"
        }, 15f, c.sub))
        content.addView(status)

        talkCard(enabled = keyOk && permsOk)

        if (left > 0) {
            header("Finish setup")
            val rows = mutableListOf<Row>()
            if (!keyOk) rows += Row(R.drawable.ic_key, "Add your Gemini key", "Free from aistudio.google.com", chevron = true, tint = c.warn) { keyDialog() }
            if (!permsOk) rows += Row(R.drawable.ic_alert, "Allow microphone & contacts", "To hear you and find people to call", chevron = true, tint = c.warn) {
                val m = missingPermissions()
                if (m.isNotEmpty()) requestPermissions(m.toTypedArray(), 1)
                else startActivity(Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, android.net.Uri.parse("package:$packageName")))
            }
            if (!controlOn) rows += Row(R.drawable.ic_shield, "Turn on Hey UC", "Accessibility → Hey UC. Puts the mic over any keyboard", chevron = true, tint = c.warn) {
                Toast.makeText(this, "Tap “Hey UC” and turn it on", Toast.LENGTH_LONG).show()
                startActivity(Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS))
            }
            group(*rows.toTypedArray())
        }

        header("Voice typing")
        group(
            switchRow(R.drawable.ic_mic, "Floating mic", "Sits on the screen edge while you type", prefs.bubbleOn) {
                prefs.bubbleOn = it; ControlService.instance?.updateBubble()
            },
            switchRow(R.drawable.ic_tiles, "Show it all the time", "Tap it anywhere to talk; while typing, tap to dictate", prefs.bubbleAlways) {
                prefs.bubbleAlways = it; ControlService.instance?.updateBubble()
            },
            Row(R.drawable.ic_text, "Writing style", styleName(prefs.style) + " · " + styleSample(prefs.style), chevron = true) { styleDialog() },
            Row(R.drawable.ic_spell, "Names to spell exactly", prefs.dictionaryList.joinToString(", ").ifEmpty { "None yet" }, chevron = true) { namesDialog() }
        )

        header("Assistant")
        val assistant = mutableListOf(
            switchRow(R.drawable.ic_wave, "“Hey UC” wake word", "Say “Hey UC” anytime · works offline, uses a little battery", prefs.wakeOn) {
                prefs.wakeOn = it; Commander.setWake(this, it)
            },
            switchRow(R.drawable.ic_listen, "Listening mode", "Talk without tapping · “okay bye” stops it", ListenService.running) {
                Commander.setListening(this, it); content.postDelayed({ render() }, 400)
            },
            switchRow(R.drawable.ic_speaker, "Speak answers", "Reads replies out loud", prefs.speakAnswers) { prefs.speakAnswers = it }
        )
        if (Build.VERSION.SDK_INT >= 33) assistant += Row(R.drawable.ic_tiles, "Quick Settings button", "Swipe down, tap Hey UC, speak", chevron = true) {
            getSystemService(StatusBarManager::class.java).requestAddTileService(
                ComponentName(this, HeyTile::class.java), "Hey UC", Icon.createWithResource(this, R.drawable.ic_wave), mainExecutor) { render() }
        }
        group(*assistant.toTypedArray())

        header("Account")
        group(
            Row(R.drawable.ic_key, "Gemini API key", if (keyOk) "Saved · ends in ${prefs.geminiKey.takeLast(4)}" else "Not added", chevron = true) { keyDialog() },
            Row(R.drawable.ic_shield, "Backup key (Groq)", if (prefs.groqKey.isNotEmpty()) "Saved · used when Gemini is busy" else "Optional", chevron = true) { groqDialog() }
        )

        val mem = prefs.memory
        if (mem.isNotEmpty()) {
            header("Hey UC remembers")
            group(*mem.map { fact -> Row(R.drawable.ic_bookmark, fact, null) { forgetDialog(fact) } }.toTypedArray())
        }

        header("Things to say")
        group(
            Row(R.drawable.ic_person, "“Dheeraj ko call lagao”", "Calls, WhatsApp messages, video calls"),
            Row(R.drawable.ic_play, "“YouTube pe Kesariya lagao”", "Songs, videos, apps, alarms, timers, torch"),
            Row(R.drawable.ic_speaker, "Select text → Read aloud", "Hey UC reads anything out loud")
        )
        content.addView(label("Messages are only drafted unless you say “bhej do”.", 13f, c.sub).apply {
            setPadding(dp(16), dp(20), dp(16), 0)
        })
    }

    /** The one primary action: a tonal card with a round mic, like a system assistant entry. */
    private fun talkCard(enabled: Boolean) {
        val r = dp(28).toFloat()
        val card = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL; gravity = Gravity.CENTER_VERTICAL
            background = pressable(c.container, r, r, ripple = c.onContainer)
            setPadding(dp(24), dp(22), dp(20), dp(22))
            alpha = if (enabled) 1f else 0.55f
            contentDescription = "Talk to Hey UC"
            setOnClickListener {
                if (enabled) startActivity(Intent(this@MainActivity, AssistActivity::class.java))
                else Toast.makeText(this@MainActivity, "Finish setup first", Toast.LENGTH_SHORT).show()
            }
        }
        val t = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
        t.addView(label("Talk to Hey UC", 22f, c.onContainer))
        t.addView(label("Call, message, play, open apps", 14f, c.onContainer).apply { alpha = 0.78f; setPadding(0, dp(4), 0, 0) })
        card.addView(t, LinearLayout.LayoutParams(0, -2, 1f))
        val mic = FrameLayout(this).apply {
            background = GradientDrawable().apply { shape = GradientDrawable.OVAL; setColor(c.accent) }
            addView(ImageView(context).apply { setImageResource(R.drawable.ic_mic); imageTintList = ColorStateList.valueOf(c.onAccent) },
                FrameLayout.LayoutParams(dp(26), dp(26), Gravity.CENTER))
        }
        card.addView(mic, LinearLayout.LayoutParams(dp(60), dp(60)))
        content.addView(card, LinearLayout.LayoutParams(-1, -2))
    }

    // MARK: Dialogs (the phone's own dialog style)

    private fun styleName(s: String) = when (s) { "devanagari" -> "हिंदी"; "english" -> "English"; "polish" -> "Polished English"; else -> "Hinglish" }
    private fun styleSample(s: String) = when (s) {
        "polish" -> "Speak Hindi, get clear, fluent English"
        "devanagari" -> "कल ऑफिस में मिलते हैं"
        "english" -> "See you at the office tomorrow"
        else -> "Kal office mein milte hain"
    }

    private fun styleDialog() {
        val ids = arrayOf("polish", "english", "roman", "devanagari")
        val names = ids.map { "${styleName(it)}  —  ${styleSample(it)}" }.toTypedArray()
        AlertDialog.Builder(this)
            .setTitle("Writing style")
            .setSingleChoiceItems(names, ids.indexOf(prefs.style).coerceAtLeast(0)) { d, i -> prefs.style = ids[i]; d.dismiss(); render() }
            .setNegativeButton("Cancel", null)
            .show()
    }

    private fun field(hintText: String, value: String = "", secret: Boolean = false) = EditText(this).apply {
        hint = hintText; setText(value); textSize = 16f; isSingleLine = true
        inputType = if (secret) InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_VISIBLE_PASSWORD or InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS
            else InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_FLAG_CAP_WORDS
    }

    private fun wrap(v: View, note: String? = null) = LinearLayout(this).apply {
        orientation = LinearLayout.VERTICAL; setPadding(dp(24), dp(8), dp(24), 0)
        if (note != null) addView(label(note, 14f, c.sub).apply { setPadding(0, 0, 0, dp(8)) })
        addView(v, LinearLayout.LayoutParams(-1, -2))
    }

    private fun keyDialog() {
        val f = field("Paste your Gemini key", secret = true)
        AlertDialog.Builder(this)
            .setTitle("Gemini API key")
            .setView(wrap(f, "Get a free key at aistudio.google.com. It stays on this phone."))
            .setPositiveButton("Save") { _, _ ->
                val v = f.text.toString().trim()
                if (v.isNotEmpty()) { prefs.geminiKey = v; Toast.makeText(this, "Key saved", Toast.LENGTH_SHORT).show() }
                render()
            }
            .setNegativeButton("Cancel", null)
            .apply { if (prefs.geminiKey.isNotEmpty()) setNeutralButton("Remove") { _, _ -> prefs.geminiKey = ""; render() } }
            .show()
        f.requestFocus()
    }

    private fun groqDialog() {
        val f = field("Paste a Groq key", secret = true)
        AlertDialog.Builder(this)
            .setTitle("Backup key (Groq)")
            .setView(wrap(f, "Optional. Used for voice typing when Gemini is busy."))
            .setPositiveButton("Save") { _, _ -> val v = f.text.toString().trim(); if (v.isNotEmpty()) prefs.groqKey = v; render() }
            .setNegativeButton("Cancel", null)
            .apply { if (prefs.groqKey.isNotEmpty()) setNeutralButton("Remove") { _, _ -> prefs.groqKey = ""; render() } }
            .show()
    }

    private fun namesDialog() {
        val f = field("Dheeraj, LeetCode, Notion", prefs.dictionary)
        AlertDialog.Builder(this)
            .setTitle("Names to spell exactly")
            .setView(wrap(f, "Separate with commas."))
            .setPositiveButton("Save") { _, _ -> prefs.dictionary = f.text.toString(); render() }
            .setNegativeButton("Cancel", null)
            .show()
    }

    private fun forgetDialog(fact: String) {
        AlertDialog.Builder(this)
            .setTitle("Forget this?")
            .setMessage(fact)
            .setPositiveButton("Forget") { _, _ -> prefs.memory = prefs.memory.filter { it != fact }; render() }
            .setNegativeButton("Keep", null)
            .show()
    }
}
