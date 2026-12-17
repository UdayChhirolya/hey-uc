package com.local.heyuc

import android.app.Activity
import android.content.Intent
import android.os.Bundle
import android.widget.Toast

/**
 * "Hey UC: padh ke sunao": select text in any app → menu → "Read aloud (Hey UC)", or Share → Hey UC.
 * Reads it in a clear voice; nothing else is spoken first.
 */
class ReadTextActivity : Activity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val text = when (intent?.action) {
            Intent.ACTION_PROCESS_TEXT -> intent.getCharSequenceExtra(Intent.EXTRA_PROCESS_TEXT)?.toString()
            Intent.ACTION_SEND -> intent.getStringExtra(Intent.EXTRA_TEXT)
            else -> null
        }
        if (text.isNullOrBlank()) {
            Toast.makeText(this, "Nothing to read", Toast.LENGTH_SHORT).show()
        } else {
            Speaker.init(this)
            Speaker.speak(text)
            Toast.makeText(this, "Reading… (Hey UC → “bas” or open the app to stop)", Toast.LENGTH_SHORT).show()
        }
        finish()
    }
}
