package com.local.heyuc

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.SystemClock

/**
 * Listening mode ("Hey UC, listening"): keeps listening without "Hey UC" — just speak a command.
 * Only "okay bye" (or the notification's Stop button) ends it.
 */
class ListenService : Service() {
    companion object {
        @Volatile var running = false
        private const val CHANNEL = "listening"
        const val STOP = "com.local.heyuc.STOP"
    }

    private val main = Handler(Looper.getMainLooper())
    @Volatile private var alive = false
    private var worker: Thread? = null

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == STOP) { stopSelf(); return START_NOT_STICKY }
        startInForeground("Listening · say “okay bye” to stop")
        if (!alive) {
            alive = true
            running = true
            Speaker.init(this)
            worker = Thread { loop() }.also { it.start() }
        }
        return START_STICKY
    }

    private fun startInForeground(text: String) {
        val nm = getSystemService(NotificationManager::class.java)
        if (Build.VERSION.SDK_INT >= 26 && nm.getNotificationChannel(CHANNEL) == null) {
            nm.createNotificationChannel(NotificationChannel(CHANNEL, "Hey UC listening", NotificationManager.IMPORTANCE_LOW))
        }
        val stop = PendingIntent.getService(this, 1, Intent(this, ListenService::class.java).setAction(STOP), PendingIntent.FLAG_IMMUTABLE)
        val open = PendingIntent.getActivity(this, 2, Intent(this, MainActivity::class.java), PendingIntent.FLAG_IMMUTABLE)
        @Suppress("DEPRECATION")
        val b = if (Build.VERSION.SDK_INT >= 26) Notification.Builder(this, CHANNEL) else Notification.Builder(this)
        val n = b.setSmallIcon(R.drawable.ic_mic).setContentTitle("Hey UC is listening").setContentText(text)
            .setContentIntent(open).setOngoing(true)
            .addAction(Notification.Action.Builder(null, "Stop", stop).build())
            .build()
        if (Build.VERSION.SDK_INT >= 30) startForeground(7, n, ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE)
        else startForeground(7, n)
    }

    private fun update(text: String) = main.post { if (alive) startInForeground(text) }

    private fun loop() {
        while (alive) {
            // Don't listen to ourselves while reading aloud.
            while (alive && Speaker.isSpeaking) SystemClock.sleep(300)
            val rec = Recorder()
            val lock = Object()
            var ended = false
            val ok = rec.start(onLevel = {}, autoStop = true, silenceMs = 900, maxMs = 20_000,
                onAutoStop = { synchronized(lock) { ended = true; lock.notifyAll() } })
            if (!ok) { SystemClock.sleep(1500); continue }
            synchronized(lock) { while (!ended && alive) lock.wait(500) }
            val spoke = rec.spoke
            val wav = rec.stop()
            if (!alive) break
            if (wav == null || !spoke) continue // only silence or noise: listen again
            update("Thinking…")
            val o = runCatching { Commander.handle(applicationContext, wav, stayOn = true) }.getOrNull()
            if (o != null && !o.ignored && o.message.isNotEmpty()) update(o.message.take(80)) else update("Listening · say “okay bye” to stop")
            SystemClock.sleep(400)
        }
    }

    override fun onDestroy() {
        alive = false
        running = false
        super.onDestroy()
    }
}
