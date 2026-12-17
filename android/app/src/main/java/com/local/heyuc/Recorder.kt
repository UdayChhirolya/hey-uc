package com.local.heyuc

import android.annotation.SuppressLint
import android.media.AudioFormat
import android.media.AudioRecord
import android.media.MediaRecorder
import java.io.ByteArrayOutputStream
import java.nio.ByteBuffer
import java.nio.ByteOrder
import kotlin.math.log10
import kotlin.math.sqrt

/**
 * 16 kHz mono microphone recording → WAV bytes (what Gemini and Whisper want).
 * With [autoStop], recording ends by itself after [silenceMs] of quiet once the user has spoken.
 */
class Recorder {
    companion object {
        const val RATE = 16_000

        fun wav(pcm: ByteArray): ByteArray {
            val h = ByteBuffer.allocate(44).order(ByteOrder.LITTLE_ENDIAN)
            h.put("RIFF".toByteArray()).putInt(36 + pcm.size).put("WAVE".toByteArray())
            h.put("fmt ".toByteArray()).putInt(16).putShort(1).putShort(1).putInt(RATE).putInt(RATE * 2).putShort(2).putShort(16)
            h.put("data".toByteArray()).putInt(pcm.size)
            return h.array() + pcm
        }

        /** Loudness of a block of 16-bit samples, in dB (about -90 silence … 0 max). */
        fun db(buf: ShortArray, n: Int): Float {
            if (n <= 0) return -90f
            var sum = 0.0
            for (i in 0 until n) { val v = buf[i] / 32768.0; sum += v * v }
            val rms = sqrt(sum / n)
            return if (rms <= 0.00003) -90f else (20 * log10(rms)).toFloat()
        }
    }

    @Volatile private var running = false
    private var thread: Thread? = null
    private val pcm = ByteArrayOutputStream()
    var spoke = false; private set
    /** Loudest moment of the last recording, 0..1 (for diagnosing a silent mic). */
    @Volatile var peak = 0f; private set

    /** Starts recording. [onLevel] gets 0..1 loudness for the animation; [onAutoStop] when silence ended it. */
    @SuppressLint("MissingPermission")
    fun start(onLevel: (Float) -> Unit, autoStop: Boolean = false, silenceMs: Int = 1400, maxMs: Int = 60_000, onAutoStop: () -> Unit = {}): Boolean {
        if (running) return true
        WakeService.hold()
        val min = AudioRecord.getMinBufferSize(RATE, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT)
        val rec = try {
            AudioRecord(MediaRecorder.AudioSource.VOICE_RECOGNITION, RATE, AudioFormat.CHANNEL_IN_MONO,
                AudioFormat.ENCODING_PCM_16BIT, maxOf(min, RATE))
        } catch (_: Exception) { WakeService.release(); return false }
        if (rec.state != AudioRecord.STATE_INITIALIZED) { rec.release(); WakeService.release(); return false }
        pcm.reset()
        spoke = false
        peak = 0f
        running = true
        rec.startRecording()
        thread = Thread {
            val buf = ShortArray(1600) // 0.1 s
            val bytes = ByteBuffer.allocate(buf.size * 2).order(ByteOrder.LITTLE_ENDIAN)
            // Background noise level: the quietest recent moments (works even if you start talking right away).
            val recent = ArrayDeque<Float>()
            var quietMs = 0
            var totalMs = 0
            while (running) {
                val n = rec.read(buf, 0, buf.size)
                if (n <= 0) continue
                bytes.clear()
                for (i in 0 until n) bytes.putShort(buf[i])
                synchronized(pcm) { pcm.write(bytes.array(), 0, n * 2) }
                val d = db(buf, n)
                // Voice is usually -50…-20 dB on this mic source: map that range to the full waveform.
                val lvl = ((d + 58f) / 38f).coerceIn(0f, 1f)
                if (lvl > peak) peak = lvl
                onLevel(lvl)
                totalMs += n * 1000 / RATE
                recent.addLast(d); if (recent.size > 50) recent.removeFirst()
                val floor = recent.sorted()[recent.size / 10].coerceIn(-80f, -35f)
                if (d > -36f || (recent.size >= 5 && d > maxOf(floor + 10f, -55f))) { spoke = true; quietMs = 0 } else quietMs += n * 1000 / RATE
                if (autoStop && ((spoke && quietMs > silenceMs) || totalMs > maxMs || (!spoke && totalMs > 7000))) {
                    running = false
                    onAutoStop()
                }
            }
            rec.stop()
            rec.release()
            WakeService.release()
        }.also { it.start() }
        return true
    }

    /** Stops and returns the recording as WAV, or null if it was too short. */
    fun stop(): ByteArray? {
        running = false
        thread?.join(1500)
        thread = null
        val data = synchronized(pcm) { pcm.toByteArray() }
        return if (data.size < RATE * 2 / 3) null else wav(data) // under ~0.3 s: nothing said
    }

    val isRecording get() = running
}
