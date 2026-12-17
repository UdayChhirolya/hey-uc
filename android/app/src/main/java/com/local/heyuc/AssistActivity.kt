package com.local.heyuc

import android.Manifest
import android.animation.LayoutTransition
import android.app.Activity
import android.content.pm.PackageManager
import android.graphics.Color
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.view.Gravity
import android.view.View
import android.view.WindowManager
import android.widget.FrameLayout
import android.widget.ImageView
import android.widget.LinearLayout
import android.widget.TextView

/**
 * "Hey UC": a dark pill that rises from the bottom, listens right away, understands the command and does it.
 * Listening = live waveform, thinking = a travelling wave, done = a check and the reply.
 * Opened from the Quick Settings tile, the app, or a long-press on the floating mic.
 */
class AssistActivity : Activity() {
    companion object { const val TEXT = "said" }
    private val main = Handler(Looper.getMainLooper())
    private val recorder = Recorder()
    private lateinit var panel: LinearLayout
    private lateinit var wave: WaveView
    private lateinit var mark: ImageView
    private lateinit var title: TextView
    private lateinit var detail: TextView
    private var working = false
    private var live: LiveListener? = null
    private var closing = false

    private fun dp(v: Number) = Ui.dp(this, v)

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        Speaker.init(this)
        window.setLayout(WindowManager.LayoutParams.MATCH_PARENT, WindowManager.LayoutParams.MATCH_PARENT)
        val outer = FrameLayout(this).apply { setOnClickListener { cancel() } }

        wave = WaveView(this, 5).apply { mode = WaveView.Mode.LIVE }
        mark = ImageView(this).apply { alpha = 0f }
        val markBox = FrameLayout(this).apply {
            addView(wave, FrameLayout.LayoutParams(dp(30), dp(26), Gravity.CENTER))
            addView(mark, FrameLayout.LayoutParams(dp(26), dp(26), Gravity.CENTER))
        }
        title = TextView(this).apply {
            textSize = 17f; setTextColor(Color.WHITE); typeface = Typeface.create("sans-serif-medium", Typeface.NORMAL)
            text = "Listening"; maxLines = 8; setLineSpacing(0f, 1.12f)
        }
        detail = TextView(this).apply {
            textSize = 14f; setTextColor(Color.parseColor("#A6FFFFFF")); setLineSpacing(0f, 1.12f)
            text = "Try “Mummy ko call lagao”"
        }
        val texts = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            layoutTransition = LayoutTransition().apply { enableTransitionType(LayoutTransition.CHANGING) }
            addView(title); addView(detail, LinearLayout.LayoutParams(-2, -2).apply { topMargin = dp(2) })
        }
        panel = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            background = GradientDrawable().apply { setColor(Palette.PILL); cornerRadius = dp(30).toFloat(); setStroke(dp(1), Palette.PILL_LINE) }
            setPadding(dp(18), dp(16), dp(22), dp(16))
            minimumHeight = dp(64)
            elevation = dp(10).toFloat()
            isClickable = true
            contentDescription = "Hey UC"
            layoutTransition = LayoutTransition().apply { enableTransitionType(LayoutTransition.CHANGING) }
            setOnClickListener {
                if (live?.active == true) live?.stopEarly()
                else if (recorder.isRecording) finishListening()
            }
            addView(markBox, LinearLayout.LayoutParams(dp(30), dp(30)).apply { rightMargin = dp(16) })
            addView(texts, LinearLayout.LayoutParams(0, -2, 1f))
        }
        outer.addView(panel, FrameLayout.LayoutParams(-1, -2, Gravity.BOTTOM).apply {
            setMargins(dp(12), 0, dp(12), dp(16))
        })
        Ui.padForSystemBars(outer)
        setContentView(outer)

        // Rise in: a short slide with a soft settle.
        panel.alpha = 0f; panel.translationY = dp(36).toFloat(); panel.scaleX = 0.94f; panel.scaleY = 0.94f
        panel.animate().alpha(1f).translationY(0f).scaleX(1f).scaleY(1f).setDuration(420).setInterpolator(Palette.enter()).start()
    }

    override fun onNewIntent(intent: android.content.Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
    }

    override fun onResume() {
        super.onResume()
        val said = intent?.getStringExtra(TEXT)
        if (said != null && !working) { intent.removeExtra(TEXT); runText(said); return }
        if (!working && !recorder.isRecording && !closing) startListening()
    }

    /** "Hey UC, …" was said in one go: the words are already here, no need to listen again. */
    private fun runText(said: String) {
        if (recorder.isRecording) recorder.stop()
        working = true
        wave.setLevel(0f)
        wave.mode = WaveView.Mode.THINKING
        set("Thinking…", "“$said”")
        Thread {
            val r = runCatching { Commander.handle(applicationContext, null, stayOn = false, text = said) }
            main.post { deliver(r) }
        }.start()
    }

    private fun deliver(r: Result<Commander.Outcome>) {
        r.onSuccess { o ->
            showResult(true, o.message.ifEmpty { "Done" }, o.heard)
            close(if (o.isAnswer) 7000L else 1400L)
        }.onFailure {
            android.util.Log.w("HeyUC", "Assistant error: ${it.message}")
            showResult(false, it.message ?: "Something went wrong", "")
            close(3500)
        }
    }

    override fun onPause() {
        super.onPause()
        if (recorder.isRecording) recorder.stop()
        if (!working) live?.cancel()
    }

    private fun startListening() {
        val prefs = Prefs(this)
        if (prefs.geminiKey.isEmpty() || checkSelfPermission(Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED) {
            startActivity(android.content.Intent(this, MainActivity::class.java)); super.finish(); return
        }
        Speaker.stop()
        if (live?.active == true) return
        if (LiveListener.available(this)) {
            // Real time: words show up as you speak, and it ends as soon as you stop.
            live = LiveListener(this,
                onLevel = { wave.setLevel(it) },
                onPartial = { set("Listening", it) },
                onFinal = { text ->
                    when {
                        closing || working -> {}
                        text == null -> startRecorder()
                        text.isBlank() -> { showResult(false, "Didn't hear anything", "Tap and try again"); close(1600) }
                        else -> runText(text)
                    }
                }).also { it.start() }
        } else startRecorder()
    }

    /** Backup when speech recognition isn't available: record, then Gemini listens to the audio. */
    private fun startRecorder() {
        val ok = recorder.start(
            onLevel = { wave.setLevel(it) },
            autoStop = true, silenceMs = 1100, maxMs = 30_000,
            onAutoStop = { main.post { finishListening() } }
        )
        if (!ok) { showResult(false, "Microphone is busy", "Another app is using it"); close(2000) }
    }

    private fun finishListening() {
        if (working) return
        // Send it even if the loudness check missed your voice: Gemini knows if anything was said.
        val wav = recorder.stop()
        if (wav == null) {
            android.util.Log.i("HeyUC", "Assistant: no speech heard")
            showResult(false, "Didn't hear anything", "Try again and speak a little closer"); close(1800); return
        }
        working = true
        wave.setLevel(0f)
        wave.mode = WaveView.Mode.THINKING
        set("Thinking…", "")
        Thread {
            val r = runCatching { Commander.handle(applicationContext, wav, stayOn = false) }
            main.post { deliver(r) }
        }.start()
    }

    private fun set(t: String, d: String) {
        title.text = t
        detail.text = d
        detail.visibility = if (d.isEmpty()) View.GONE else View.VISIBLE
    }

    /** Waveform → check (or alert), then the reply. */
    private fun showResult(ok: Boolean, t: String, d: String) {
        mark.setImageResource(if (ok) R.drawable.ic_check else R.drawable.ic_alert)
        mark.imageTintList = android.content.res.ColorStateList.valueOf(if (ok) Color.WHITE else Color.parseColor("#FFB4A9"))
        wave.animate().alpha(0f).scaleX(0.6f).scaleY(0.6f).setDuration(140).start()
        mark.scaleX = 0.5f; mark.scaleY = 0.5f
        mark.animate().alpha(1f).scaleX(1f).scaleY(1f).setStartDelay(60).setDuration(280).setInterpolator(Palette.enter()).start()
        set(t, d)
    }

    private fun close(afterMs: Long) = main.postDelayed({ finish() }, afterMs)

    private fun cancel() {
        live?.cancel()
        if (recorder.isRecording) recorder.stop()
        finish()
    }

    override fun finish() {
        if (closing) return
        closing = true
        main.removeCallbacksAndMessages(null)
        panel.animate().cancel()
        panel.animate().alpha(0f).translationY(dp(24).toFloat()).scaleX(0.96f).scaleY(0.96f)
            .setDuration(200).setInterpolator(Palette.exit())
            .withEndAction {
                super.finish()
                @Suppress("DEPRECATION") overridePendingTransition(0, 0)
            }.start()
    }
}
