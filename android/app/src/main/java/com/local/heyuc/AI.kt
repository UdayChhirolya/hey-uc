package com.local.heyuc

import android.util.Base64
import org.json.JSONArray
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.net.HttpURLConnection
import java.net.URL
import java.util.UUID
import java.util.concurrent.Executors
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit

class Step(val action: String, val target: String, val text: String)
class CommandResult(val heard: String, val steps: List<Step>)

/** Gemini (main) and Groq Whisper (backup). All calls are blocking: run them off the main thread. */
class AI(private val prefs: Prefs) {

    companion object {
        /** Fast, with a big free daily quota. The next model starts if the first is slow or busy. */
        val models = listOf("gemini-3.5-flash-lite", "gemini-flash-lite-latest", "gemini-3-flash-preview", "gemini-flash-latest")
        /** Models whose free daily quota ran out: skipped for an hour so we don't wait on them every time. */
        private val exhausted = java.util.concurrent.ConcurrentHashMap<String, Long>()
        private val pool = Executors.newCachedThreadPool()
        private const val HOST = "https://generativelanguage.googleapis.com/v1beta/models/"
    }

    class AIError(msg: String) : Exception(msg)

    // MARK: Dictation

    fun transcribe(wav: ByteArray, appHint: String?): String {
        val system = Prompts.dictation(prefs.style, prefs.dictionaryList, appHint)
        val parts = JSONArray()
            .put(JSONObject().put("inlineData", JSONObject().put("mimeType", "audio/wav").put("data", b64(wav))))
            .put(JSONObject().put("text", "Write out this dictation as final text."))
        return try {
            generate(system, parts, json = false, deadlineSec = 12)
        } catch (e: Exception) {
            // Backup: Groq Whisper words, cleaned by Gemini text (or as they are).
            if (prefs.groqKey.isEmpty()) throw e
            val raw = groqWhisper(wav)
            if (raw.isBlank()) return ""
            try {
                generate(Prompts.cleanTranscript(prefs.style, prefs.dictionaryList),
                    JSONArray().put(JSONObject().put("text", "<transcript>\n$raw\n</transcript>")), json = false, deadlineSec = 6)
            } catch (_: Exception) { raw }
        }
    }

    // MARK: Commands

    fun command(wav: ByteArray, screen: String?, stayOn: Boolean, apps: List<String> = emptyList()): CommandResult {
        val system = Prompts.command(prefs.style, prefs.memory, prefs.recent, screen, stayOn, apps)
        val parts = JSONArray()
            .put(JSONObject().put("inlineData", JSONObject().put("mimeType", "audio/wav").put("data", b64(wav))))
            .put(JSONObject().put("text", "Turn this spoken command into steps."))
        val raw = try {
            generate(system, parts, json = true, deadlineSec = 10)
        } catch (e: Exception) {
            if (prefs.groqKey.isEmpty()) throw e
            val said = groqWhisper(wav)
            if (said.isBlank()) return CommandResult("", emptyList())
            generate(system, JSONArray().put(JSONObject().put("text",
                "The user said (speech-to-text, may contain mistakes): \"$said\"\nTurn this spoken command into steps.")), json = true, deadlineSec = 8)
        }
        return parse(raw)
    }

    /** A command that a speech recognizer already turned into text ("Hey UC …" said in one go). */
    fun commandText(said: String, screen: String?, apps: List<String> = emptyList()): CommandResult {
        val system = Prompts.command(prefs.style, prefs.memory, prefs.recent, screen, false, apps)
        return parse(generate(system, JSONArray().put(JSONObject().put("text",
            "The user said (speech-to-text, may contain mistakes; Hindi words may be spelled oddly): \"$said\"\nTurn this spoken command into steps.")), json = true, deadlineSec = 10))
    }

    fun ask(question: String): String =
        generate("You are Hey UC, a helpful assistant. Answer briefly in the user's language style (Hinglish if they wrote Hinglish). Plain text, no markdown.",
            JSONArray().put(JSONObject().put("text", question)), json = false, deadlineSec = 12)

    private fun parse(raw: String): CommandResult {
        val obj = try { JSONObject(raw) } catch (_: Exception) { return CommandResult("", emptyList()) }
        val arr = obj.optJSONArray("steps") ?: JSONArray()
        val steps = (0 until arr.length()).mapNotNull { i ->
            val s = arr.optJSONObject(i) ?: return@mapNotNull null
            Step(s.optString("action"), s.optString("target"), s.optString("text"))
        }
        return CommandResult(obj.optString("heard"), steps)
    }

    // MARK: Gemini

    private val stepsSchema: JSONObject = JSONObject("""
        {"type":"OBJECT","properties":{"heard":{"type":"STRING"},"steps":{"type":"ARRAY","items":{"type":"OBJECT",
        "properties":{"action":{"type":"STRING"},"target":{"type":"STRING"},"text":{"type":"STRING"}},"required":["action","target","text"]}}},
        "required":["heard","steps"]}
    """.trimIndent())

    /** Starts the first model; if it hasn't answered in 2.5 s (or fails), the next one starts too. First answer wins. */
    fun generate(system: String, parts: JSONArray, json: Boolean, deadlineSec: Int): String {
        val key = prefs.geminiKey
        if (key.isEmpty()) throw AIError("Add your Gemini API key in Hey UC settings.")
        val now = System.currentTimeMillis()
        val chain = models.filter { (exhausted[it] ?: 0L) < now }.ifEmpty { models }
        val results = LinkedBlockingQueue<Pair<String, Result<String>>>()
        val started = System.currentTimeMillis()
        var launched = 0
        var finished = 0
        var lastError: Throwable? = null
        fun launch() {
            val model = chain[launched++]
            pool.execute { results.put(model to runCatching { callGemini(model, key, system, parts, json, deadlineSec) }) }
        }
        launch()
        while (true) {
            val left = deadlineSec * 1000L - (System.currentTimeMillis() - started)
            if (left <= 0) throw AIError("Gemini is not answering right now.")
            val got = results.poll(minOf(left, 2500L), TimeUnit.MILLISECONDS)
            if (got == null) { if (launched < chain.size) launch(); continue }
            val (model, r) = got
            finished++
            r.onSuccess { android.util.Log.i("HeyUC", "Gemini $model answered in ${System.currentTimeMillis() - started} ms"); return it }
            lastError = r.exceptionOrNull()
            val msg = lastError?.message ?: ""
            android.util.Log.w("HeyUC", "Gemini $model failed: ${msg.take(90)}")
            if (msg.contains("API key")) throw lastError!!
            // The key's Google project has no free tier at all: every model will say the same, so stop now.
            if (msg.contains("free tier is not available", true)) throw AIError(
                "This Gemini key's project has no free tier. Turn on billing for it at aistudio.google.com, or make a key in a project that has the free tier.")
            if (msg.contains("quota", true)) exhausted[model] = System.currentTimeMillis() + 60 * 60_000L
            if (launched < chain.size) launch()
            else if (finished >= launched) throw AIError(
                if (msg.contains("quota", true)) "Gemini's free limit for today is used up. Add a Groq backup key in Hey UC, or try later."
                else msg.ifEmpty { "Gemini failed" })
        }
    }

    private fun callGemini(model: String, key: String, system: String, parts: JSONArray, json: Boolean, timeoutSec: Int): String {
        val config = JSONObject().put("temperature", 0.1)
        if (model.startsWith("gemini-3")) config.put("thinkingConfig", JSONObject().put("thinkingLevel", "low"))
        if (json) { config.put("responseMimeType", "application/json"); config.put("responseSchema", stepsSchema) }
        val body = JSONObject()
            .put("systemInstruction", JSONObject().put("parts", JSONArray().put(JSONObject().put("text", system))))
            .put("contents", JSONArray().put(JSONObject().put("role", "user").put("parts", parts)))
            .put("generationConfig", config)
        val (status, text) = post("$HOST$model:generateContent", body.toString().toByteArray(), "application/json",
            mapOf("x-goog-api-key" to key), timeoutSec)
        if (status != 200) {
            val msg = runCatching { JSONObject(text).getJSONObject("error").getString("message") }.getOrDefault("HTTP $status")
            throw AIError(if (status == 400 && msg.contains("API key", true)) "The Gemini API key isn't valid." else "Gemini: ${msg.take(120)}")
        }
        val cands = JSONObject(text).optJSONArray("candidates") ?: return ""
        val ps = cands.optJSONObject(0)?.optJSONObject("content")?.optJSONArray("parts") ?: return ""
        val sb = StringBuilder()
        for (i in 0 until ps.length()) {
            val part = ps.getJSONObject(i)
            if (!part.optBoolean("thought")) sb.append(part.optString("text"))
        }
        return sb.toString().trim()
    }

    // MARK: Groq Whisper (backup)

    fun groqWhisper(wav: ByteArray): String {
        val boundary = "B-" + UUID.randomUUID()
        val out = ByteArrayOutputStream()
        fun field(k: String, v: String) = out.write("--$boundary\r\nContent-Disposition: form-data; name=\"$k\"\r\n\r\n$v\r\n".toByteArray())
        field("model", "whisper-large-v3-turbo")
        field("response_format", "json")
        field("temperature", "0")
        if (prefs.dictionary.isNotBlank()) field("prompt", prefs.dictionary.take(400))
        out.write("--$boundary\r\nContent-Disposition: form-data; name=\"file\"; filename=\"audio.wav\"\r\nContent-Type: audio/wav\r\n\r\n".toByteArray())
        out.write(wav)
        out.write("\r\n--$boundary--\r\n".toByteArray())
        val (status, text) = post("https://api.groq.com/openai/v1/audio/transcriptions", out.toByteArray(),
            "multipart/form-data; boundary=$boundary", mapOf("Authorization" to "Bearer ${prefs.groqKey}"), 10)
        if (status != 200) throw AIError("Groq error $status")
        return JSONObject(text).optString("text").trim()
    }

    // MARK: HTTP

    private fun post(url: String, body: ByteArray, type: String, headers: Map<String, String>, timeoutSec: Int): Pair<Int, String> {
        val c = URL(url).openConnection() as HttpURLConnection
        c.requestMethod = "POST"
        c.connectTimeout = 6000
        c.readTimeout = timeoutSec * 1000
        c.doOutput = true
        c.setRequestProperty("Content-Type", type)
        headers.forEach { (k, v) -> c.setRequestProperty(k, v) }
        c.outputStream.use { it.write(body) }
        val status = c.responseCode
        val text = (if (status in 200..299) c.inputStream else c.errorStream)?.bufferedReader()?.use { it.readText() } ?: ""
        c.disconnect()
        return status to text
    }

    private fun b64(b: ByteArray) = Base64.encodeToString(b, Base64.NO_WRAP)
}
