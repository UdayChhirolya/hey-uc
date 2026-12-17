package com.local.heyuc

import android.accessibilityservice.AccessibilityService
import android.accessibilityservice.GestureDescription
import android.graphics.Path
import android.graphics.Rect
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.view.accessibility.AccessibilityEvent
import android.view.accessibility.AccessibilityNodeInfo

/**
 * "Hey UC control" (Settings → Accessibility): lets Hey UC see the screen and act like a finger —
 * back / home / lock, scroll, tap things by their text, type, and press WhatsApp's send button.
 */
class ControlService : AccessibilityService() {
    companion object {
        @Volatile var instance: ControlService? = null
        val isOn get() = instance != null
    }

    private val main = Handler(Looper.getMainLooper())

    private var bubble: Bubble? = null
    private val checkKeyboard = Runnable { updateBubble() }

    private var buttonCallback: Any? = null

    override fun onServiceConnected() {
        instance = this; bubble = Bubble(this)
        // The system accessibility button (side shortcut) opens "Talk to Hey UC" instead of switching us off.
        if (Build.VERSION.SDK_INT >= 26) {
            val cb = object : android.accessibilityservice.AccessibilityButtonController.AccessibilityButtonCallback() {
                override fun onClicked(controller: android.accessibilityservice.AccessibilityButtonController) { openAssistant() }
            }
            accessibilityButtonController.registerAccessibilityButtonCallback(cb, main)
            buttonCallback = cb
        }
        main.postDelayed({ updateBubble() }, 300)
        if (Prefs(this).wakeOn && !WakeService.running) Commander.setWake(this, true)
    }

    fun openAssistant(text: String? = null) {
        val i = android.content.Intent(this, AssistActivity::class.java)
            .addFlags(android.content.Intent.FLAG_ACTIVITY_NEW_TASK or android.content.Intent.FLAG_ACTIVITY_CLEAR_TOP)
        if (text != null) i.putExtra(AssistActivity.TEXT, text)
        runCatching { startActivity(i) }.onFailure { android.util.Log.w("HeyUC", "Open assistant: ${it.message}") }
    }
    override fun onDestroy() { bubble?.destroy(); instance = null; super.onDestroy() }
    override fun onUnbind(intent: android.content.Intent?): Boolean { bubble?.destroy(); instance = null; return super.onUnbind(intent) }

    override fun onAccessibilityEvent(event: AccessibilityEvent?) {
        // Keyboard opened or closed somewhere: show or hide the floating button (debounced).
        main.removeCallbacks(checkKeyboard)
        main.postDelayed(checkKeyboard, 120)
    }

    /** Shows the floating button while a keyboard (Gboard or any other) is on screen. */
    fun updateBubble() {
        val b = bubble ?: return
        if (!Prefs(this).bubbleOn) { b.hide(); return }
        val ws = try { windows } catch (_: Exception) { emptyList() }
        val ime = ws.firstOrNull { it.type == android.view.accessibility.AccessibilityWindowInfo.TYPE_INPUT_METHOD }
        val imePkg = ime?.root?.packageName?.toString()
        if (ime != null && imePkg != packageName) {
            val app = ws.firstOrNull { it.isActive }?.root?.packageName?.toString()
            val label = app?.let { runCatching { packageManager.getApplicationLabel(packageManager.getApplicationInfo(it, 0)).toString() }.getOrNull() }
            b.show(label, typing = true)
        } else if (Prefs(this).bubbleAlways) b.show(null, typing = false)
        else b.hide()
    }

    /** Puts dictated text into the focused text box at the cursor (paste; if the app refuses, set the text). */
    fun insert(text: String): Boolean {
        val f = findInputFocus() ?: return copy(text)
        val before = f.text?.toString() ?: ""
        val cm = getSystemService(android.content.ClipboardManager::class.java)
        val old = cm.primaryClip
        val sep = run {
            val pos = f.textSelectionStart
            val prev = if (!f.isShowingHintText && pos > 0 && pos <= before.length) before[pos - 1] else ' '
            if (prev.isWhitespace()) "" else " "
        }
        cm.setPrimaryClip(android.content.ClipData.newPlainText("Hey UC", sep + text))
        val pasted = f.performAction(AccessibilityNodeInfo.ACTION_PASTE)
        main.postDelayed({ if (old != null) cm.setPrimaryClip(old) }, 600)
        if (pasted) return true
        // Fallback: write the whole text with ours inserted at the cursor.
        val cur = if (f.isShowingHintText) "" else before
        val at = f.textSelectionStart.takeIf { it in 0..cur.length } ?: cur.length
        val end = f.textSelectionEnd.takeIf { it in at..cur.length } ?: at
        val next = cur.substring(0, at) + sep + text + cur.substring(end)
        val args = Bundle().apply { putCharSequence(AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE, next) }
        if (!f.performAction(AccessibilityNodeInfo.ACTION_SET_TEXT, args)) return copy(text)
        val caret = at + sep.length + text.length
        f.performAction(AccessibilityNodeInfo.ACTION_SET_SELECTION, Bundle().apply {
            putInt(AccessibilityNodeInfo.ACTION_ARGUMENT_SELECTION_START_INT, caret)
            putInt(AccessibilityNodeInfo.ACTION_ARGUMENT_SELECTION_END_INT, caret)
        })
        return true
    }

    private fun findInputFocus(): AccessibilityNodeInfo? {
        rootInActiveWindow?.findFocus(AccessibilityNodeInfo.FOCUS_INPUT)?.let { return it }
        for (w in try { windows } catch (_: Exception) { emptyList() }) {
            w.root?.findFocus(AccessibilityNodeInfo.FOCUS_INPUT)?.let { if (it.isEditable) return it }
        }
        return null
    }

    private fun copy(text: String): Boolean {
        getSystemService(android.content.ClipboardManager::class.java).setPrimaryClip(android.content.ClipData.newPlainText("Hey UC", text))
        return false
    }
    override fun onInterrupt() {}

    fun global(name: String): Boolean = when (name) {
        "back" -> performGlobalAction(GLOBAL_ACTION_BACK)
        "home" -> performGlobalAction(GLOBAL_ACTION_HOME)
        "recents" -> performGlobalAction(GLOBAL_ACTION_RECENTS)
        "notifications" -> performGlobalAction(GLOBAL_ACTION_NOTIFICATIONS)
        "quick_settings" -> performGlobalAction(GLOBAL_ACTION_QUICK_SETTINGS)
        "lock_screen" -> Build.VERSION.SDK_INT >= 28 && performGlobalAction(GLOBAL_ACTION_LOCK_SCREEN)
        "screenshot" -> Build.VERSION.SDK_INT >= 28 && performGlobalAction(GLOBAL_ACTION_TAKE_SCREENSHOT)
        "scroll_down" -> scroll(true)
        "scroll_up" -> scroll(false)
        else -> false
    }

    /** Swipes like a finger in the middle of the screen. */
    fun scroll(down: Boolean): Boolean {
        val m = resources.displayMetrics
        val x = m.widthPixels / 2f
        val (y1, y2) = if (down) m.heightPixels * 0.72f to m.heightPixels * 0.30f else m.heightPixels * 0.30f to m.heightPixels * 0.72f
        val path = Path().apply { moveTo(x, y1); lineTo(x, y2) }
        return dispatchGesture(GestureDescription.Builder().addStroke(GestureDescription.StrokeDescription(path, 0, 280)).build(), null, null)
    }

    private fun tap(r: Rect): Boolean {
        val path = Path().apply { moveTo(r.exactCenterX(), r.exactCenterY()) }
        return dispatchGesture(GestureDescription.Builder().addStroke(GestureDescription.StrokeDescription(path, 0, 60)).build(), null, null)
    }

    private fun walk(node: AccessibilityNodeInfo?, depth: Int = 0, visit: (AccessibilityNodeInfo) -> Unit) {
        if (node == null || depth > 40) return
        visit(node)
        for (i in 0 until node.childCount) walk(node.getChild(i), depth + 1, visit)
    }

    private fun label(n: AccessibilityNodeInfo): String =
        (n.text?.toString() ?: n.contentDescription?.toString() ?: "").replace("\n", " ").trim()

    /** Visible texts on screen, one per line (for Gemini's <screen> and for "read the screen"). */
    fun screenText(limit: Int = 4000): String {
        val sb = StringBuilder()
        val seen = HashSet<String>()
        walk(rootInActiveWindow) { n ->
            val t = label(n)
            if (t.isNotEmpty() && n.isVisibleToUser && seen.add(t) && sb.length < limit) sb.append(t).append('\n')
        }
        return sb.toString().trim()
    }

    /** Taps the visible item whose text best matches [target]. */
    fun click(target: String): Boolean {
        val want = target.lowercase().trim()
        if (want.isEmpty()) return false
        var best: AccessibilityNodeInfo? = null
        var bestScore = 0
        walk(rootInActiveWindow) { n ->
            if (!n.isVisibleToUser) return@walk
            val t = label(n).lowercase()
            if (t.isEmpty()) return@walk
            val score = when {
                t == want -> 100
                t.startsWith(want) -> 80
                t.contains(want) -> 60
                want.contains(t) && t.length > 3 -> 40
                else -> 0
            }
            if (score > bestScore) { bestScore = score; best = n }
        }
        val n = best ?: return false
        var c: AccessibilityNodeInfo? = n
        while (c != null && !c.isClickable) c = c.parent
        if (c != null && c.performAction(AccessibilityNodeInfo.ACTION_CLICK)) return true
        val r = Rect(); n.getBoundsInScreen(r)
        return tap(r)
    }

    /** Types into the focused text field (adds to what's there). */
    fun typeAppend(text: String): Boolean {
        val f = rootInActiveWindow?.findFocus(AccessibilityNodeInfo.FOCUS_INPUT) ?: return false
        val existing = if (f.isShowingHintText) "" else (f.text?.toString() ?: "")
        val args = Bundle().apply {
            putCharSequence(AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE,
                if (existing.isEmpty()) text else "$existing $text")
        }
        return f.performAction(AccessibilityNodeInfo.ACTION_SET_TEXT, args)
    }

    /** Presses WhatsApp's send button once it appears (the chat opens a moment after the link). */
    fun pressWhatsAppSend(triesLeft: Int = 12, done: (Boolean) -> Unit) {
        val root = rootInActiveWindow
        val pkg = root?.packageName?.toString() ?: ""
        if (pkg.startsWith("com.whatsapp")) {
            val btn = root!!.findAccessibilityNodeInfosByViewId("$pkg:id/send").firstOrNull()
                ?: root.findAccessibilityNodeInfosByText("Send").firstOrNull { it.className?.contains("Image") == true }
            if (btn != null && btn.isVisibleToUser) {
                val ok = btn.performAction(AccessibilityNodeInfo.ACTION_CLICK)
                return done(ok)
            }
        }
        if (triesLeft <= 0) return done(false)
        main.postDelayed({ pressWhatsAppSend(triesLeft - 1, done) }, 400)
    }

    /** Taps WhatsApp's voice / video call button in an open chat. */
    fun pressWhatsAppCall(video: Boolean, triesLeft: Int = 12, done: (Boolean) -> Unit) {
        val root = rootInActiveWindow
        if (root?.packageName?.toString()?.startsWith("com.whatsapp") == true) {
            val words = if (video) listOf("Video call") else listOf("Voice call", "Call")
            for (w in words) {
                val n = root.findAccessibilityNodeInfosByText(w).firstOrNull { it.isVisibleToUser }
                    ?: findByDesc(root, w)
                if (n != null) {
                    var c: AccessibilityNodeInfo? = n
                    while (c != null && !c.isClickable) c = c.parent
                    return done(c?.performAction(AccessibilityNodeInfo.ACTION_CLICK) == true)
                }
            }
        }
        if (triesLeft <= 0) return done(false)
        main.postDelayed({ pressWhatsAppCall(video, triesLeft - 1, done) }, 400)
    }

    private fun findByDesc(root: AccessibilityNodeInfo, desc: String): AccessibilityNodeInfo? {
        var found: AccessibilityNodeInfo? = null
        walk(root) { n -> if (found == null && n.isVisibleToUser && n.contentDescription?.toString().equals(desc, true)) found = n }
        return found
    }
}
