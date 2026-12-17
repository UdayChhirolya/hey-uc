package com.local.heyuc

import android.content.Context
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.RectF
import android.os.SystemClock
import android.view.View
import kotlin.math.abs
import kotlin.math.sin

/**
 * The Hey UC voice mark: a few rounded bars.
 * IDLE = still logo, LIVE = follows your voice, THINKING = a soft wave travelling across.
 * Heights glide toward their targets every frame, so nothing ever jumps.
 */
class WaveView(context: Context, private val bars: Int = 5, color: Int = Color.WHITE,
               private val idleShape: FloatArray? = null, private val gap: Float = 0.85f) : View(context) {
    enum class Mode { IDLE, LIVE, THINKING }

    companion object {
        /** The Hey UC logo: sound bars that form an "H". */
        val H_MARK = floatArrayOf(0.62f, 1f, 0.22f, 0.22f, 0.22f, 1f, 0.62f)
    }

    var mode = Mode.IDLE
        set(v) { field = v; postInvalidateOnAnimation() }

    private val paint = Paint(Paint.ANTI_ALIAS_FLAG).apply { this.color = color }
    private val heights = FloatArray(bars) { idle(it) }
    private val rect = RectF()
    @Volatile private var target = 0f
    private var level = 0f

    var color: Int
        get() = paint.color
        set(v) { paint.color = v; invalidate() }

    /** 0..1 loudness from the recorder (any thread). */
    fun setLevel(v: Float) { target = v.coerceIn(0f, 1f) }

    /** Center-high envelope, so the mark keeps its shape at every volume. */
    private fun envelope(i: Int): Float {
        val mid = (bars - 1) / 2f
        return 1f - 0.55f * (abs(i - mid) / mid.coerceAtLeast(1f))
    }

    private fun idle(i: Int) = idleShape?.getOrNull(i) ?: (0.28f + 0.58f * ((envelope(i) - 0.45f) / 0.55f))

    override fun onDraw(canvas: Canvas) {
        val t = SystemClock.uptimeMillis() / 1000f
        // Fast attack, slow release: speech feels lively, silence settles calmly.
        level += (target - level) * (if (target > level) 0.45f else 0.12f)
        var moving = mode != Mode.IDLE
        for (i in 0 until bars) {
            val want = when (mode) {
                Mode.IDLE -> idle(i)
                Mode.LIVE -> {
                    val wobble = 0.72f + 0.28f * sin(t * 11f + i * 1.9f)
                    maxOf(0.14f + 0.2f * envelope(i), 0.16f + 0.84f * (level * 1.25f).coerceAtMost(1f) * envelope(i) * wobble)
                }
                Mode.THINKING -> 0.22f + 0.5f * (0.5f + 0.5f * sin(t * 5.2f - i * 0.9f)) * envelope(i).coerceAtLeast(0.7f)
            }
            heights[i] += (want - heights[i]) * 0.22f
            if (abs(want - heights[i]) > 0.002f) moving = true
        }

        val w = width - paddingLeft - paddingRight
        val h = height - paddingTop - paddingBottom
        if (w <= 0 || h <= 0) return
        val barW = w / (bars + (bars - 1) * gap)
        val cy = paddingTop + h / 2f
        for (i in 0 until bars) {
            val bh = (heights[i] * h).coerceAtLeast(barW)
            val x = paddingLeft + i * barW * (1 + gap)
            rect.set(x, cy - bh / 2, x + barW, cy + bh / 2)
            canvas.drawRoundRect(rect, barW / 2, barW / 2, paint)
        }
        if (moving) postInvalidateOnAnimation()
    }
}
