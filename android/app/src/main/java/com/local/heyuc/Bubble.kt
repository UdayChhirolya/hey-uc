package com.local.heyuc

import android.Manifest
import android.animation.ValueAnimator
import android.annotation.SuppressLint
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Color
import android.graphics.PixelFormat
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.view.Gravity
import android.view.HapticFeedbackConstants
import android.view.MotionEvent
import android.view.View
import android.view.WindowManager
import android.widget.FrameLayout
import android.widget.ImageView
import android.widget.LinearLayout
import android.widget.TextView
import android.widget.Toast
import kotlin.math.abs

/**
 * The floating Hey UC mic: a small dark pill at the screen edge while any keyboard is open.
 * Tap → it widens into a live waveform with a timer; tap again → the text is typed into the box.
 * Long-press → a Hey UC command. Drag → move it to the other edge or up and down.
 */
class Bubble(private val service: ControlService) {
    private val main = Handler(Looper.getMainLooper())
    private val wm = service.getSystemService(WindowManager::class.java)
    private val prefs = Prefs(service)
    private val recorder = Recorder()
    private fun dp(v: Number) = Ui.dp(service, v)

    private val small = dp(40)          // collapsed pill (a circle)
    private val wide = dp(156)          // while recording
    private val pad = dp(10)            // room for the shadow
    private val inset = dp(6)           // gap from the screen edge

    private val pillBg = GradientDrawable().apply {
        setColor(Palette.PILL); cornerRadius = small / 2f; setStroke(dp(1), Palette.PILL_LINE)
    }
    private val wave = WaveView(service, 7, idleShape = WaveView.H_MARK, gap = 0.5f).apply { setPadding(dp(10), dp(12), dp(10), dp(12)) }
    private val check = ImageView(service).apply { setImageResource(R.drawable.ic_check); setPadding(dp(10), dp(10), dp(10), dp(10)); alpha = 0f }
    private val dot = View(service).apply { background = GradientDrawable().apply { shape = GradientDrawable.OVAL; setColor(Palette.REC) } }
    private val timer = TextView(service).apply {
        textSize = 13f; setTextColor(Color.WHITE); typeface = Typeface.create("sans-serif-medium", Typeface.NORMAL)
        fontFeatureSettings = "tnum"; text = "0:00"
    }
    /** Writing mode while you speak: EN = polished English, HI = Hinglish. Swipe the pill up / down to switch. */
    private val chip = TextView(service).apply {
        textSize = 11f; setTextColor(Color.WHITE); typeface = Typeface.create("sans-serif-medium", Typeface.NORMAL)
        letterSpacing = 0.06f; gravity = Gravity.CENTER
        background = GradientDrawable().apply { setColor(Color.parseColor("#2EFFFFFF")); cornerRadius = dp(10).toFloat() }
        setPadding(dp(8), dp(3), dp(6), dp(3))
        setCompoundDrawablesWithIntrinsicBounds(0, 0, R.drawable.ic_updown, 0)
        compoundDrawablePadding = dp(4)
    }
    private val meta = LinearLayout(service).apply {
        orientation = LinearLayout.HORIZONTAL; gravity = Gravity.CENTER_VERTICAL; alpha = 0f
        addView(chip, LinearLayout.LayoutParams(-2, -2).apply { rightMargin = dp(10) })
        addView(dot, LinearLayout.LayoutParams(dp(7), dp(7)).apply { rightMargin = dp(6) })
        addView(timer)
    }

    private fun modeLabel() = when (prefs.style) { "polish", "english" -> "EN"; "devanagari" -> "हि"; else -> "HI" }

    /** Swipe up → polished English, swipe down → Hinglish. The label slides the way you swiped. */
    private fun switchMode(down: Boolean) {
        val want = if (down) "roman" else "polish"
        val dir = if (down) 1f else -1f
        if (prefs.style == want) {
            chip.animate().translationY(dir * dp(4)).setDuration(90).withEndAction {
                chip.animate().translationY(0f).setDuration(200).setInterpolator(Palette.enter()).start()
            }.start()
            return
        }
        prefs.style = want
        pill.performHapticFeedback(HapticFeedbackConstants.CLOCK_TICK)
        chip.animate().translationY(dir * dp(12)).alpha(0f).setDuration(110).setInterpolator(Palette.exit()).withEndAction {
            chip.text = modeLabel()
            chip.translationY = -dir * dp(12)
            chip.animate().translationY(0f).alpha(1f).setDuration(260).setInterpolator(Palette.enter()).start()
        }.start()
        Toast.makeText(service, if (down) "Hinglish" else "Polished English", Toast.LENGTH_SHORT).show()
    }
    private val pill = FrameLayout(service).apply {
        background = pillBg
        elevation = dp(4).toFloat()
        addView(meta, FrameLayout.LayoutParams(-2, -2))
        addView(wave, FrameLayout.LayoutParams(small, small))
        addView(check, FrameLayout.LayoutParams(small, small))
        contentDescription = "Hey UC"
    }
    private val root = FrameLayout(service).apply {
        clipChildren = false; clipToPadding = false
        setPadding(pad, pad, pad, pad)
        addView(pill, FrameLayout.LayoutParams(small, small))
    }
    private val params = WindowManager.LayoutParams(
        small + 2 * pad, small + 2 * pad,
        WindowManager.LayoutParams.TYPE_ACCESSIBILITY_OVERLAY,
        WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or WindowManager.LayoutParams.FLAG_NOT_TOUCH_MODAL or
            WindowManager.LayoutParams.FLAG_LAYOUT_NO_LIMITS,
        PixelFormat.TRANSLUCENT
    ).apply { gravity = Gravity.TOP or Gravity.START }

    private var shown = false
    private var state = "idle" // idle, recording, working, done
    private var appName: String? = null
    private var recStart = 0L
    private var widthAnim: ValueAnimator? = null
    private val tick = object : Runnable {
        override fun run() {
            if (state != "recording") return
            val s = ((SystemClock.uptimeMillis() - recStart) / 1000).toInt()
            timer.text = "%d:%02d".format(s / 60, s % 60)
            main.postDelayed(this, 250)
        }
    }

    init {
        applySide()
        setupTouch()
    }

    val busy get() = state != "idle"

    private var typing = false

    // MARK: Docking — after a few idle seconds the pill fades and tucks into the edge; a tap brings it back.

    private var docked = false
    private val dock = Runnable {
        if (state != "idle" || docked || !shown) return@Runnable
        docked = true
        val dir = if (prefs.bubbleRight) 1 else -1
        pill.animate().translationX(dir * small * 0.55f).alpha(0.15f).scaleX(0.86f).scaleY(0.86f)
            .setStartDelay(0).setDuration(520).setInterpolator(Palette.standard()).start()
    }

    private fun scheduleDock(after: Long = 5000) {
        main.removeCallbacks(dock)
        if (state == "idle") main.postDelayed(dock, after)
    }

    private fun undock() {
        main.removeCallbacks(dock)
        if (!docked) return
        docked = false
        pill.animate().translationX(0f).alpha(1f).scaleX(1f).scaleY(1f)
            .setStartDelay(0).setDuration(360).setInterpolator(Palette.enter()).start()
    }

    fun show(forApp: String?, typing: Boolean) {
        val startedTyping = typing && !this.typing
        if (state == "idle") { appName = forApp; this.typing = typing }
        if (shown && startedTyping) { undock(); scheduleDock(8000) }
        if (shown) {
            // It may be on its way out: bring it back.
            root.animate().cancel(); root.animate().alpha(1f).scaleX(1f).scaleY(1f).setDuration(160).setInterpolator(Palette.enter()).start()
            return
        }
        val m = service.resources.displayMetrics
        applySide()
        params.width = small + 2 * pad
        params.x = edgeX(params.width)
        params.y = (m.heightPixels * prefs.bubbleY).toInt().coerceIn(dp(80), m.heightPixels - dp(200))
        try { wm.addView(root, params); shown = true } catch (_: Exception) { return }
        root.alpha = 0f; root.scaleX = 0.6f; root.scaleY = 0.6f
        root.pivotX = if (prefs.bubbleRight) params.width.toFloat() else 0f
        root.pivotY = params.height / 2f
        root.animate().alpha(1f).scaleX(1f).scaleY(1f).setDuration(320).setInterpolator(Palette.enter()).start()
        docked = false; pill.translationX = 0f; pill.alpha = 1f; pill.scaleX = 1f; pill.scaleY = 1f
        scheduleDock(if (typing) 8000 else 5000)
    }

    fun hide() {
        if (!shown || busy) return
        root.animate().cancel()
        root.animate().alpha(0f).scaleX(0.7f).scaleY(0.7f).setDuration(160).setInterpolator(Palette.exit())
            .withEndAction {
                if (busy) return@withEndAction
                shown = false
                try { wm.removeView(root) } catch (_: Exception) {}
            }.start()
    }

    fun destroy() {
        if (recorder.isRecording) recorder.stop()
        state = "idle"
        main.removeCallbacksAndMessages(null)
        if (shown) { shown = false; try { wm.removeView(root) } catch (_: Exception) {} }
    }

    // MARK: Layout

    /** x for the window so the pill sits [inset] away from its edge. */
    private fun edgeX(winW: Int): Int {
        val w = service.resources.displayMetrics.widthPixels
        return if (prefs.bubbleRight) w - winW + pad - inset else -pad + inset
    }

    /** The pill grows away from the edge it's on; the waveform stays by the edge. */
    private fun applySide() {
        val side = if (prefs.bubbleRight) Gravity.END else Gravity.START
        val far = if (prefs.bubbleRight) Gravity.START else Gravity.END
        (pill.layoutParams as? FrameLayout.LayoutParams)?.gravity = side or Gravity.CENTER_VERTICAL
        (wave.layoutParams as FrameLayout.LayoutParams).gravity = side or Gravity.CENTER_VERTICAL
        (check.layoutParams as FrameLayout.LayoutParams).gravity = side or Gravity.CENTER_VERTICAL
        (meta.layoutParams as FrameLayout.LayoutParams).apply {
            gravity = far or Gravity.CENTER_VERTICAL
            leftMargin = dp(16); rightMargin = dp(16)
        }
        pill.requestLayout()
    }

    private fun setWindowWidth(w: Int) {
        if (!shown || params.width == w) return
        params.width = w
        params.x = edgeX(w)
        try { wm.updateViewLayout(root, params) } catch (_: Exception) {}
    }

    private fun animatePill(to: Int, enter: Boolean, end: () -> Unit = {}) {
        widthAnim?.cancel()
        val lp = pill.layoutParams
        widthAnim = ValueAnimator.ofInt(lp.width, to).apply {
            duration = if (enter) 420 else 280
            interpolator = if (enter) Palette.enter() else Palette.standard()
            addUpdateListener { lp.width = it.animatedValue as Int; pill.layoutParams = lp }
            addListener(object : android.animation.AnimatorListenerAdapter() {
                override fun onAnimationEnd(a: android.animation.Animator) { end() }
            })
            start()
        }
    }

    // MARK: States

    private fun toRecording() {
        state = "recording"
        undock()
        recStart = SystemClock.uptimeMillis()
        timer.text = "0:00"
        chip.text = modeLabel(); chip.translationY = 0f; chip.alpha = 1f
        main.post(tick)
        setWindowWidth(wide + 2 * pad)
        animatePill(wide, enter = true)
        meta.animate().alpha(1f).setStartDelay(120).setDuration(220).setInterpolator(Palette.standard()).start()
        wave.mode = WaveView.Mode.LIVE
        pill.performHapticFeedback(HapticFeedbackConstants.CONTEXT_CLICK)
    }

    private fun toWorking() {
        state = "working"
        main.removeCallbacks(tick)
        meta.animate().alpha(0f).setStartDelay(0).setDuration(120).start()
        animatePill(small, enter = false) { if (state != "recording") setWindowWidth(small + 2 * pad) }
        wave.setLevel(0f)
        wave.mode = WaveView.Mode.THINKING
    }

    private fun toDone(ok: Boolean) {
        if (!ok) { toIdle(); return }
        state = "done"
        wave.animate().alpha(0f).scaleX(0.6f).scaleY(0.6f).setDuration(140).start()
        check.scaleX = 0.5f; check.scaleY = 0.5f
        check.animate().alpha(1f).scaleX(1f).scaleY(1f).setDuration(260).setInterpolator(Palette.enter()).start()
        main.postDelayed({ toIdle() }, 900)
    }

    private fun toIdle() {
        state = "idle"
        main.removeCallbacks(tick)
        meta.animate().alpha(0f).setStartDelay(0).setDuration(120).start()
        if (pill.layoutParams.width != small) animatePill(small, enter = false) { setWindowWidth(small + 2 * pad) }
        check.animate().alpha(0f).scaleX(0.6f).scaleY(0.6f).setDuration(140).start()
        wave.mode = WaveView.Mode.IDLE
        wave.animate().alpha(1f).scaleX(1f).scaleY(1f).setStartDelay(80).setDuration(220).setInterpolator(Palette.enter()).start()
        scheduleDock()
        // If the keyboard went away while we were busy, leave now.
        main.postDelayed({ ControlService.instance?.updateBubble() }, 400)
    }

    // MARK: Touch

    @SuppressLint("ClickableViewAccessibility")
    private fun setupTouch() {
        var downX = 0f; var downY = 0f; var startX = 0; var startY = 0
        var dragging = false; var longFired = false; var wakeTap = false; var swiped = false
        val longPress = Runnable {
            if (!dragging && state == "idle") { longFired = true; pill.performHapticFeedback(HapticFeedbackConstants.LONG_PRESS); openAssistant() }
        }
        root.setOnTouchListener { _, e ->
            when (e.action) {
                MotionEvent.ACTION_DOWN -> {
                    downX = e.rawX; downY = e.rawY; startX = params.x; startY = params.y
                    dragging = false; longFired = false; swiped = false
                    main.removeCallbacks(dock)
                    wakeTap = docked
                    if (docked) undock()
                    else {
                        pill.animate().scaleX(0.92f).scaleY(0.92f).setDuration(90).setInterpolator(Palette.standard()).start()
                        main.postDelayed(longPress, 500)
                    }
                }
                MotionEvent.ACTION_MOVE -> {
                    val dy = e.rawY - downY
                    if (state == "recording" && !swiped && abs(dy) > dp(20) && abs(dy) > abs(e.rawX - downX)) {
                        swiped = true; switchMode(down = dy > 0)
                    }
                    if (!dragging && state == "idle" && (abs(e.rawX - downX) > dp(8) || abs(e.rawY - downY) > dp(8))) {
                        dragging = true; main.removeCallbacks(longPress)
                    }
                    if (dragging) {
                        params.x = startX + (e.rawX - downX).toInt(); params.y = startY + (e.rawY - downY).toInt()
                        try { wm.updateViewLayout(root, params) } catch (_: Exception) {}
                    }
                }
                MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> {
                    main.removeCallbacks(longPress)
                    if (!wakeTap) pill.animate().scaleX(1f).scaleY(1f).setDuration(220).setInterpolator(Palette.enter()).start()
                    if (dragging) snapToEdge()
                    else if (!wakeTap && !swiped && !longFired && e.action == MotionEvent.ACTION_UP) tapped()
                    scheduleDock()
                }
            }
            true
        }
    }

    private fun snapToEdge() {
        val m = service.resources.displayMetrics
        val right = params.x + params.width / 2 > m.widthPixels / 2
        prefs.bubbleRight = right
        prefs.bubbleY = params.y.toFloat() / m.heightPixels
        applySide()
        val target = edgeX(params.width)
        ValueAnimator.ofInt(params.x, target).apply {
            duration = 300; interpolator = Palette.enter()
            addUpdateListener { params.x = it.animatedValue as Int; try { wm.updateViewLayout(root, params) } catch (_: Exception) {} }
            start()
        }
    }

    // MARK: Dictation

    private fun tapped() {
        when (state) {
            "idle" -> if (typing) startDictation() else { pill.performHapticFeedback(HapticFeedbackConstants.CONTEXT_CLICK); openAssistant() }
            "recording" -> finishDictation()
        }
    }

    private fun startDictation() {
        if (service.checkSelfPermission(Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED) {
            toast("Open Hey UC and allow the microphone"); return
        }
        if (prefs.geminiKey.isEmpty()) { toast("Add your Gemini key in Hey UC"); return }
        Speaker.stop()
        val ok = recorder.start(onLevel = { wave.setLevel(it) }, autoStop = false, maxMs = 120_000)
        if (!ok) { toast("Microphone is busy"); return }
        toRecording()
        android.util.Log.i("HeyUC", "Bubble: recording for $appName")
    }

    private fun finishDictation() {
        val wav = recorder.stop()
        if (wav == null) { toIdle(); return }
        toWorking()
        val app = appName
        Thread {
            val t0 = System.currentTimeMillis()
            val r = runCatching { AI(prefs).transcribe(wav, app) }
            android.util.Log.i("HeyUC", "Bubble dictation (${wav.size / 32000.0}s audio, peak ${"%.2f".format(recorder.peak)}, $app) in ${System.currentTimeMillis() - t0} ms → " +
                (r.getOrNull()?.let { "${it.length} chars" } ?: "error ${r.exceptionOrNull()?.message}"))
            main.post {
                var ok = false
                r.onSuccess { text ->
                    if (text.isNotBlank()) {
                        prefs.lastDictation = text
                        ok = true
                        if (!service.insert(text)) toast("Copied — paste it")
                    } else toast("Didn't catch that")
                }.onFailure { toast(it.message ?: "Something went wrong") }
                toDone(ok)
            }
        }.start()
    }

    private fun openAssistant() {
        service.startActivity(Intent(service, AssistActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
    }

    private fun toast(s: String) = Toast.makeText(service, s, Toast.LENGTH_SHORT).show()
}
