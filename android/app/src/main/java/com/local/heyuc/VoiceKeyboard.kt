package com.local.heyuc

import android.Manifest
import android.annotation.SuppressLint
import android.content.pm.PackageManager
import android.inputmethodservice.InputMethodService
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.view.Gravity
import android.view.KeyEvent
import android.view.MotionEvent
import android.view.View
import android.view.inputmethod.EditorInfo
import android.view.inputmethod.InputMethodManager
import android.widget.FrameLayout
import android.widget.LinearLayout
import android.widget.TextView

/**
 * Hey UC Keyboard: the phone version of Fn dictation. Tap the mic, speak (Hinglish is fine), tap again —
 * clean, punctuated text is typed into whatever app you're in. Hold the mic to talk while holding.
 */
class VoiceKeyboard : InputMethodService() {
    private val main = Handler(Looper.getMainLooper())
    private lateinit var prefs: Prefs
    private lateinit var ai: AI
    private val recorder = Recorder()
    private lateinit var status: TextView
    private lateinit var mic: TextView
    private lateinit var ring: View
    private var busy = false
    private var downAt = 0L
    private var startedOnDown = false

    override fun onCreate() {
        super.onCreate()
        prefs = Prefs(this)
        ai = AI(prefs)
    }

    @SuppressLint("ClickableViewAccessibility")
    override fun onCreateInputView(): View {
        val c = this
        val root = LinearLayout(c).apply {
            orientation = LinearLayout.VERTICAL
            setBackgroundColor(Ui.BG)
            setPadding(Ui.dp(c, 10), Ui.dp(c, 8), Ui.dp(c, 10), Ui.dp(c, 10))
        }
        status = Ui.text(c, "Tap the mic and speak", 13f, Ui.DIM).apply { gravity = Gravity.CENTER }
        root.addView(status, LinearLayout.LayoutParams(-1, Ui.dp(c, 26)))

        // Mic in the middle, with a ring that grows with your voice.
        val micBox = FrameLayout(c)
        ring = View(c).apply { background = Ui.circle(Ui.ACCENT); alpha = 0.25f }
        mic = TextView(c).apply {
            text = "🎤"; textSize = 30f; gravity = Gravity.CENTER
            background = Ui.circle(Ui.ACCENT)
        }
        micBox.addView(ring, FrameLayout.LayoutParams(Ui.dp(c, 96), Ui.dp(c, 96), Gravity.CENTER))
        micBox.addView(mic, FrameLayout.LayoutParams(Ui.dp(c, 76), Ui.dp(c, 76), Gravity.CENTER))
        root.addView(micBox, LinearLayout.LayoutParams(-1, Ui.dp(c, 110)))

        mic.setOnTouchListener { _, e ->
            when (e.action) {
                MotionEvent.ACTION_DOWN -> {
                    downAt = SystemClock.uptimeMillis()
                    startedOnDown = !recorder.isRecording && !busy
                    if (startedOnDown) startRecording()
                }
                MotionEvent.ACTION_UP -> {
                    val held = SystemClock.uptimeMillis() - downAt
                    // Held down = push-to-talk; a quick tap = toggle (tap again to finish).
                    if (recorder.isRecording && (!startedOnDown || held > 600)) finishRecording()
                }
            }
            true
        }

        // Bottom row: switch keyboard · paste last · space · backspace · enter
        val row = LinearLayout(c).apply { orientation = LinearLayout.HORIZONTAL }
        fun add(v: View, weight: Float) {
            row.addView(v, LinearLayout.LayoutParams(0, Ui.dp(c, 46), weight).apply { setMargins(Ui.dp(c, 3), 0, Ui.dp(c, 3), 0) })
        }
        add(Ui.key(c, "🌐").apply { setOnClickListener { switchKeyboard() } }, 1f)
        add(Ui.key(c, "↺", 18f).apply { setOnClickListener { if (prefs.lastDictation.isNotEmpty()) commit(prefs.lastDictation) } }, 1f)
        add(Ui.key(c, "space", 14f).apply { setOnClickListener { currentInputConnection?.commitText(" ", 1) } }, 3f)
        add(Ui.key(c, "⌫").apply { setupRepeat(this) { deleteBack() } }, 1.2f)
        add(Ui.key(c, "⏎").apply { setOnClickListener { enter() } }, 1.2f)
        root.addView(row, LinearLayout.LayoutParams(-1, -2))
        // Keep the keys above the gesture bar (Android 15+ draws keyboards edge to edge too).
        root.setOnApplyWindowInsetsListener { v, insets ->
            val bottom = if (Build.VERSION.SDK_INT >= 30) insets.getInsets(android.view.WindowInsets.Type.navigationBars()).bottom
                         else @Suppress("DEPRECATION") insets.systemWindowInsetBottom
            v.setPadding(v.paddingLeft, v.paddingTop, v.paddingRight, Ui.dp(c, 10) + bottom)
            insets
        }
        return root
    }

    override fun onStartInputView(info: EditorInfo?, restarting: Boolean) {
        super.onStartInputView(info, restarting)
        if (::status.isInitialized && !recorder.isRecording && !busy) {
            status.text = if (checkSelfPermission(Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED)
                "Open the Hey UC app once and allow the microphone" else if (prefs.geminiKey.isEmpty()) "Add your Gemini key in the Hey UC app" else "Tap the mic and speak"
        }
    }

    override fun onFinishInputView(finishingInput: Boolean) {
        super.onFinishInputView(finishingInput)
        if (recorder.isRecording) { recorder.stop(); setIdle("Tap the mic and speak") }
    }

    private fun startRecording() {
        if (checkSelfPermission(Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED) {
            status.text = "Open the Hey UC app once and allow the microphone"; return
        }
        Speaker.stop()
        val ok = recorder.start(onLevel = { lvl -> main.post { ring.scaleX = 0.8f + lvl * 0.5f; ring.scaleY = ring.scaleX } })
        if (!ok) { status.text = "Microphone is busy"; return }
        mic.background = Ui.circle(Ui.RED)
        mic.text = "■"
        status.text = "Listening… tap to finish"
    }

    private fun finishRecording() {
        val wav = recorder.stop()
        ring.scaleX = 1f; ring.scaleY = 1f
        if (wav == null) { setIdle("Didn't hear anything"); return }
        busy = true
        mic.background = Ui.circle(Ui.KEY)
        mic.text = "…"
        status.text = "Writing…"
        val pkg = currentInputEditorInfo?.packageName
        val appName = pkg?.let { runCatching { packageManager.getApplicationLabel(packageManager.getApplicationInfo(it, 0)).toString() }.getOrNull() }
        Thread {
            val t0 = System.currentTimeMillis()
            val result = runCatching { ai.transcribe(wav, appName) }
            android.util.Log.i("HeyUC", "Dictation (${wav.size / 32000.0}s audio, app $appName) in ${System.currentTimeMillis() - t0} ms → " +
                (result.getOrNull()?.let { "${it.length} chars" } ?: "error ${result.exceptionOrNull()?.message}"))
            main.post {
                busy = false
                result.onSuccess { text ->
                    if (text.isBlank()) setIdle("Didn't catch that")
                    else { commit(text); prefs.lastDictation = text; setIdle("Tap the mic and speak") }
                }.onFailure { setIdle(it.message ?: "Something went wrong") }
            }
        }.start()
    }

    private fun setIdle(msg: String) {
        mic.background = Ui.circle(Ui.ACCENT)
        mic.text = "🎤"
        status.text = msg
    }

    private fun commit(text: String) {
        val ic = currentInputConnection ?: return
        // Add a space if we're continuing after a word.
        val before = ic.getTextBeforeCursor(1, 0)?.toString() ?: ""
        val sep = if (before.isNotEmpty() && !before.last().isWhitespace()) " " else ""
        ic.commitText(sep + text, 1)
    }

    private fun deleteBack() {
        val ic = currentInputConnection ?: return
        val sel = ic.getSelectedText(0)
        if (!sel.isNullOrEmpty()) ic.commitText("", 1) else ic.deleteSurroundingText(1, 0)
    }

    private fun enter() {
        val ic = currentInputConnection ?: return
        val action = (currentInputEditorInfo?.imeOptions ?: 0) and EditorInfo.IME_MASK_ACTION
        if (action != EditorInfo.IME_ACTION_NONE && action != EditorInfo.IME_ACTION_UNSPECIFIED &&
            (currentInputEditorInfo?.imeOptions ?: 0) and EditorInfo.IME_FLAG_NO_ENTER_ACTION == 0) ic.performEditorAction(action)
        else {
            ic.sendKeyEvent(KeyEvent(KeyEvent.ACTION_DOWN, KeyEvent.KEYCODE_ENTER))
            ic.sendKeyEvent(KeyEvent(KeyEvent.ACTION_UP, KeyEvent.KEYCODE_ENTER))
        }
    }

    private fun switchKeyboard() {
        if (Build.VERSION.SDK_INT >= 28 && switchToNextInputMethod(false)) return
        getSystemService(InputMethodManager::class.java).showInputMethodPicker()
    }

    @SuppressLint("ClickableViewAccessibility")
    private fun setupRepeat(v: View, action: () -> Unit) {
        val repeat = object : Runnable { override fun run() { action(); main.postDelayed(this, 60) } }
        v.setOnTouchListener { _, e ->
            when (e.action) {
                MotionEvent.ACTION_DOWN -> { action(); main.postDelayed(repeat, 400) }
                MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> main.removeCallbacks(repeat)
            }
            true
        }
    }
}
