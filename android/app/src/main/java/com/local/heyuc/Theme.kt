package com.local.heyuc

import android.content.Context
import android.content.res.Configuration
import android.graphics.Color
import android.os.Build
import android.view.animation.PathInterpolator

/**
 * Colours that follow the phone: Material You (wallpaper) colours on Android 12+, light or dark with the system.
 * The voice pill is always near-black with white, like the Mac app's pill.
 */
class Palette(private val c: Context) {
    val dark = (c.resources.configuration.uiMode and Configuration.UI_MODE_NIGHT_MASK) == Configuration.UI_MODE_NIGHT_YES
    private val sys = Build.VERSION.SDK_INT >= 31
    private fun s(id: Int, fallback: String) = if (sys) c.getColor(id) else Color.parseColor(fallback)

    val bg = if (dark) s(android.R.color.system_neutral1_900, "#121316") else s(android.R.color.system_neutral1_50, "#F1F1F6")
    val surface = if (dark) s(android.R.color.system_neutral1_800, "#25262B") else s(android.R.color.system_neutral1_10, "#FCFCFF")
    val ink = if (dark) s(android.R.color.system_neutral1_50, "#E4E4EA") else s(android.R.color.system_neutral1_900, "#1A1B20")
    val sub = if (dark) s(android.R.color.system_neutral2_200, "#C4C6D0") else s(android.R.color.system_neutral2_700, "#44464F")
    val accent = if (dark) s(android.R.color.system_accent1_200, "#B4C4FF") else s(android.R.color.system_accent1_600, "#3F5BD8")
    val onAccent = if (dark) s(android.R.color.system_accent1_800, "#102A7A") else Color.WHITE
    val container = if (dark) s(android.R.color.system_accent1_700, "#2A3F9E") else s(android.R.color.system_accent1_100, "#DCE1FF")
    val onContainer = if (dark) s(android.R.color.system_accent1_100, "#DCE1FF") else s(android.R.color.system_accent1_900, "#00164E")
    val warn = if (dark) Color.parseColor("#FFB4A9") else Color.parseColor("#B3261E")
    val good = if (dark) Color.parseColor("#7DDC9A") else Color.parseColor("#1E7A3E")

    companion object {
        /** The voice pill (same in light and dark). */
        val PILL = Color.parseColor("#F21C1C1E")
        val PILL_LINE = Color.parseColor("#1FFFFFFF")
        val REC = Color.parseColor("#FF453A")

        /** Material "emphasized" curves: things arrive fast and settle softly, leave quickly. */
        fun enter() = PathInterpolator(0.05f, 0.7f, 0.1f, 1f)
        fun exit() = PathInterpolator(0.3f, 0f, 0.8f, 0.15f)
        fun standard() = PathInterpolator(0.2f, 0f, 0f, 1f)
    }
}
