import AVFoundation
import Foundation

/// Groq: Whisper speech-to-text and very fast LLMs. With a Groq key this is Hey UC's main (fastest) path:
/// audio → Whisper (~0.3 s) → cleanup / command understanding by a fast LLM (~0.3 s). Gemini is the backup.
struct GroqClient {
    let apiKey: String
    var base = "https://api.groq.com/openai/v1"
    var whisperModel = "whisper-large-v3-turbo"

    /// Fast chat models, best first. The first one this key can use is remembered.
    private static let preferredModels = ["openai/gpt-oss-120b", "llama-3.3-70b-versatile", "openai/gpt-oss-20b",
                                          "meta-llama/llama-4-scout-17b-16e-instruct", "llama-3.1-8b-instant"]
    nonisolated(unsafe) private static var chosenModel: String?
    private static let session: URLSession = {
        let c = URLSessionConfiguration.default
        c.timeoutIntervalForRequest = 8
        c.httpMaximumConnectionsPerHost = 4
        return URLSession(configuration: c)
    }()

    // MARK: Speech → text

    /// Raw words as spoken (Hindi may come back in Devanagari; the cleanup step writes it in the user's style).
    func transcribe(_ wav: URL, prompt: String) async throws -> String {
        let audio = AudioCompressor.m4a(from: wav)
        let (data, name, mime): (Data, String, String)
        if let audio { (data, name, mime) = (audio, "audio.m4a", "audio/mp4") }
        else { (data, name, mime) = (try Data(contentsOf: wav), "audio.wav", "audio/wav") }

        let boundary = "B-\(UUID().uuidString)"
        var body = Data()
        func field(_ k: String, _ v: String) {
            body.append("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(k)\"\r\n\r\n\(v)\r\n".data(using: .utf8)!)
        }
        field("model", whisperModel)
        field("response_format", "json")
        field("temperature", "0")
        if !prompt.isEmpty { field("prompt", String(prompt.prefix(800))) }
        body.append("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\(name)\"\r\nContent-Type: \(mime)\r\n\r\n".data(using: .utf8)!)
        body.append(data)
        body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)

        var req = URLRequest(url: URL(string: base + "/audio/transcriptions")!)
        req.httpMethod = "POST"
        req.timeoutInterval = 8
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        let started = Date()
        let (resp, status) = try await send(req, body: body)
        guard status == 200, let json = try? JSONSerialization.jsonObject(with: resp) as? [String: Any] else {
            throw BoloError.message("Groq Whisper error \(status): \(Self.errorText(resp))")
        }
        Log.write(String(format: "Groq Whisper answered in %.2fs (%d KB sent)", Date().timeIntervalSince(started), data.count / 1024))
        return (json["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: Text → text

    /// The same cleanup rules as Gemini (self-corrections, fillers, script style, lists).
    func clean(_ raw: String, style: ScriptStyle, appName: String?, dictionary: [String],
               snippets: [(trigger: String, text: String)], note: Bool) async throws -> String {
        let system = GeminiClient.prompt(audio: false, style: style, appName: appName, dictionary: dictionary, snippets: snippets, note: note)
        var user = "<transcript>\n\(raw)\n</transcript>"
        switch style {
        case .roman:
            user += "\n\nWrite the result in Hinglish using ONLY Roman (English) letters, the way Indians text: \"Kal office mein milte hain\". Convert every Hindi word written in Devanagari into Roman letters (कल → kal, मीटिंग → meeting). The output must not contain any Devanagari characters."
        case .polish, .english:
            user += "\n\nThe output must be in English only (no Devanagari, no Hindi words)."
        case .devanagari: break
        }
        var text = try await chat(system: system, user: user, json: false).trimmingCharacters(in: .whitespacesAndNewlines)
        // Still came back in Devanagari: one quick pass that only changes the script.
        if style != .devanagari, Self.hasDevanagari(text) {
            Log.write("Groq kept Devanagari; converting to \(style == .roman ? "Roman Hinglish" : "English")")
            let ask = style == .roman
                ? "Rewrite this text in Roman (English) letters as Hinglish, the way Indians text (e.g. \"Kal office mein milte hain\"). Keep the exact words and meaning; only change the script. Output only the text."
                : "Translate this text into natural, fluent English. Output only the text."
            if let fixed = try? await chat(system: ask, user: text, json: false), !fixed.isEmpty { text = fixed.trimmingCharacters(in: .whitespacesAndNewlines) }
        }
        return text
    }

    static func hasDevanagari(_ s: String) -> Bool {
        s.unicodeScalars.contains { (0x0900...0x097F).contains($0.value) }
    }

    /// "Hey UC …" from text: same instructions and JSON as the Gemini command path.
    func command(text: String, context: CommandContext) async throws -> CommandResult {
        var user = ""
        if let screen = context.screen, !screen.isEmpty { user += "<screen>\n\(screen)\n</screen>\n" }
        user += "The user said: \"Hey UC \(text)\"\nTurn this spoken command into steps. Reply with only JSON: {\"heard\": string, \"steps\": [{\"action\": string, \"target\": string, \"text\": string}]}"
        let raw = try await chat(system: GeminiClient.commandPrompt(context), user: user, json: true)
        let heard = ((try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [String: Any])?["heard"] as? String ?? text
        return CommandResult(steps: GeminiClient.decodeSteps(raw), heard: heard)
    }

    private func chat(system: String, user: String, json: Bool) async throws -> String {
        let model = try await Self.model(apiKey: apiKey, base: base)
        var body: [String: Any] = [
            "model": model,
            "messages": [["role": "system", "content": system], ["role": "user", "content": user]],
            "temperature": 0.1,
            "max_completion_tokens": 2048,
        ]
        if model.hasPrefix("openai/gpt-oss") { body["reasoning_effort"] = "low" }
        if json { body["response_format"] = ["type": "json_object"] }
        var req = URLRequest(url: URL(string: base + "/chat/completions")!)
        req.httpMethod = "POST"
        req.timeoutInterval = 8
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        let started = Date()
        let (data, status) = try await send(req, body: try JSONSerialization.data(withJSONObject: body))
        guard status == 200, let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let msg = ((obj["choices"] as? [[String: Any]])?.first?["message"] as? [String: Any])?["content"] as? String else {
            if status == 404 || status == 400 { Self.chosenModel = nil } // model gone: pick again next time
            throw BoloError.message("Groq error \(status): \(Self.errorText(data))")
        }
        Log.write(String(format: "Groq %@ answered in %.2fs", model, Date().timeIntervalSince(started)))
        return msg
    }

    private static func model(apiKey: String, base: String) async throws -> String {
        if let m = chosenModel { return m }
        var req = URLRequest(url: URL(string: base + "/models")!)
        req.timeoutInterval = 6
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        let (data, resp) = try await session.data(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200, let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = obj["data"] as? [[String: Any]] else {
            throw BoloError.message(status == 401 ? "The Groq key isn't valid." : "Groq error \(status)")
        }
        let ids = Set(list.compactMap { $0["id"] as? String })
        guard let pick = preferredModels.first(where: ids.contains) ?? ids.sorted().first(where: { !$0.contains("whisper") && !$0.contains("guard") && !$0.contains("tts") }) else {
            throw BoloError.message("No Groq chat model available.")
        }
        chosenModel = pick
        Log.write("Groq chat model: \(pick)")
        return pick
    }

    /// Opens the connection early (TLS handshake), so the first real request is fast.
    static func warmUp(apiKey: String) {
        guard !apiKey.isEmpty, Date().timeIntervalSince(lastWarm) > 45 else { return }
        lastWarm = Date()
        Task.detached {
            _ = try? await model(apiKey: apiKey, base: "https://api.groq.com/openai/v1")
            var req = URLRequest(url: URL(string: "https://api.groq.com/openai/v1/models")!)
            req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
            _ = try? await session.data(for: req) // keeps a connection open for the real request
        }
    }
    nonisolated(unsafe) private static var lastWarm = Date.distantPast

    private func send(_ req: URLRequest, body: Data) async throws -> (Data, Int) {
        let (data, resp) = try await Self.session.upload(for: req, from: body)
        return (data, (resp as? HTTPURLResponse)?.statusCode ?? 0)
    }

    private static func errorText(_ data: Data) -> String {
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let e = obj["error"] as? [String: Any], let m = e["message"] as? String { return String(m.prefix(160)) }
        return String((String(data: data, encoding: .utf8) ?? "").prefix(160))
    }
}

/// 16 kHz WAV → small AAC (.m4a): about 8x less to upload, same accuracy for speech.
enum AudioCompressor {
    static func m4a(from wav: URL) -> Data? {
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("heyuc-\(UUID().uuidString).m4a")
        defer { try? FileManager.default.removeItem(at: out) }
        do {
            let input = try AVAudioFile(forReading: wav)
            let settings: [String: Any] = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 16_000,
                                           AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 32_000]
            let output = try AVAudioFile(forWriting: out, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
            guard let buf = AVAudioPCMBuffer(pcmFormat: input.processingFormat, frameCapacity: 16_000) else { return nil }
            while input.framePosition < input.length {
                try input.read(into: buf)
                if buf.frameLength == 0 { break }
                try output.write(from: buf)
            }
        } catch {
            Log.write("Audio compression failed, sending WAV: \(error.localizedDescription)")
            return nil
        }
        return try? Data(contentsOf: out)
    }
}
