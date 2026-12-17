package com.local.heyuc

import android.content.Context
import android.graphics.Color
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.view.Gravity
import android.widget.TextView

/** Small helpers so the screens can be built in code (no extra libraries). */
object Ui {
    val BG = Color.parseColor("#0E0F13")
    val CARD = Color.parseColor("#1A1C23")
    val KEY = Color.parseColor("#262933")
    val TEXT = Color.parseColor("#F2F3F5")
    val DIM = Color.parseColor("#9AA0AC")
    val ACCENT = Color.parseColor("#4C8DFF")
    val RED = Color.parseColor("#FF4D5E")
    val GREEN = Color.parseColor("#34C77B")

    fun dp(c: Context, v: Number): Int = (v.toFloat() * c.resources.displayMetrics.density + 0.5f).toInt()

    fun round(color: Int, radius: Float, stroke: Int = 0, strokeColor: Int = 0) = GradientDrawable().apply {
        setColor(color); cornerRadius = radius
        if (stroke > 0) setStroke(stroke, strokeColor)
    }

    fun circle(color: Int) = GradientDrawable().apply { shape = GradientDrawable.OVAL; setColor(color) }

    fun text(c: Context, s: String, size: Float = 15f, color: Int = TEXT, bold: Boolean = false) = TextView(c).apply {
        text = s; textSize = size; setTextColor(color)
        if (bold) typeface = Typeface.create("sans-serif-medium", Typeface.NORMAL)
    }

    /** Android 15+ draws apps edge to edge: keep content clear of the status bar and gesture bar. */
    fun padForSystemBars(v: android.view.View, extraTop: Int = 0, extraBottom: Int = 0) {
        val l = v.paddingLeft; val t = v.paddingTop; val r = v.paddingRight; val b = v.paddingBottom
        v.setOnApplyWindowInsetsListener { view, insets ->
            val (top, bottom) = if (android.os.Build.VERSION.SDK_INT >= 30) {
                val i = insets.getInsets(android.view.WindowInsets.Type.systemBars() or android.view.WindowInsets.Type.displayCutout())
                i.top to i.bottom
            } else {
                @Suppress("DEPRECATION") (insets.systemWindowInsetTop to insets.systemWindowInsetBottom)
            }
            view.setPadding(l, t + top + extraTop, r, b + bottom + extraBottom)
            insets
        }
        v.requestApplyInsets()
    }

    fun key(c: Context, label: String, size: Float = 18f) = TextView(c).apply {
        text = label; textSize = size; setTextColor(TEXT); gravity = Gravity.CENTER
        background = round(KEY, dp(c, 10).toFloat())
        isClickable = true; isFocusable = false
    }
}
