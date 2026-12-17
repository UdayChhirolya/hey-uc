import AppKit
import AVFoundation

/// Reads text out loud: a natural Gemini voice (first sentence starts in ~2 s, the rest is fetched while it plays),
/// or the Mac's own voice instantly when there's no key / no internet.

final class ReadAloud: NSObject, AVAudioPlayerDelegate, AVSpeechSynthesizerDelegate, @unchecked Sendable {
    static let shared = ReadAloud()

    /// Called when reading starts (true) and ends (false).
    var onChange: ((Bool) -> Void)?
    private(set) var isReading = false

    private var chunks: [String] = []
    private var fetches: [Int: Task<Data?, Never>] = [:]
    private var index = 0
    private var player: AVAudioPlayer?
    private let synth = AVSpeechSynthesizer()
    private var generation = 0
    private var apiKey = ""
    /// Microsoft Azure Speech (free tier: 5 lakh characters a month). Used first when set; Gemini is the backup.
    var azureKey = ""
    var azureRegion = "centralindia"
    private var voice = "Kore"

    override init() {
        super.init()
        synth.delegate = self
    }

    // MARK: Start / stop

    func read(_ raw: String, apiKey: String, natural: Bool, voice: String) {
        stop()
        let text = Self.speakable(raw)
        guard !text.isEmpty else { return }
        generation += 1
        self.apiKey = apiKey
        self.voice = voice
        isReading = true
        onChange?(true)
        Log.write("Reading aloud \(text.count) characters")
        if voice == Self.personalVoiceID {
            // Your own voice (Apple Personal Voice), made on this Mac. Falls back to the professional voice.
            Task { @MainActor in
                if let mine = await Self.personalVoice() {
                    self.speakWithMac(text, voice: mine)
                } else {
                    Log.write("Personal Voice not available, using the professional voice")
                    self.voice = "Charon"
                    self.startGemini(text, natural: natural, apiKey: apiKey)
                }
            }
            return
        }
        startGemini(text, natural: natural, apiKey: apiKey)
    }

    static let personalVoiceID = "personal"

    /// The user's Personal Voice, if they made one and allowed Hey UC to use it.
    static func personalVoice() async -> AVSpeechSynthesisVoice? {
        let status = await withCheckedContinuation { c in
            AVSpeechSynthesizer.requestPersonalVoiceAuthorization { c.resume(returning: $0) }
        }
        guard status == .authorized else { return nil }
        return AVSpeechSynthesisVoice.speechVoices().first { $0.voiceTraits.contains(.isPersonalVoice) }
    }

    private func startGemini(_ text: String, natural: Bool, apiKey: String) {
        if natural && (!apiKey.isEmpty || !azureKey.isEmpty) {
            chunks = Self.split(text)
            index = 0
            prefetch()
            Task { await playCurrent(generation) }
        } else {
            speakWithMac(text)
        }
    }

    func stop() {
        guard isReading else { return }
        generation += 1
        fetches.values.forEach { $0.cancel() }
        fetches = [:]
        chunks = []
        player?.stop()
        player = nil
        if synth.isSpeaking { synth.stopSpeaking(at: .immediate) }
        isReading = false
        onChange?(false)
    }

    // MARK: Gemini voice

    private func prefetch() {
        for i in index..<min(index + 2, chunks.count) where fetches[i] == nil {
            let chunk = chunks[i], key = apiKey, voice = voice, azure = azureKey, region = azureRegion
            fetches[i] = Task.detached {
                if !azure.isEmpty, let audio = await Self.azureSynthesize(chunk, key: azure, region: region) { return audio }
                return key.isEmpty ? nil : await Self.synthesize(chunk, apiKey: key, voice: voice)
            }
        }
    }

    private func playCurrent(_ gen: Int) async {
        guard gen == generation else { return }
        guard index < chunks.count else { finish(); return }
        prefetch()
        let audio = await fetches[index]?.value
        guard gen == generation else { return }
        guard let audio, let p = try? AVAudioPlayer(data: audio) else {
            // Gemini didn't answer: read the rest with the Mac's voice so nothing is lost.
            Log.write("Gemini voice unavailable (free quota used up or offline), using the Mac voice")
            let rest = chunks[index...].joined(separator: " ")
            fetches.values.forEach { $0.cancel() }
            fetches = [:]
            chunks = []
            speakWithMac(rest)
            return
        }
        fetches[index] = nil
        player = p
        p.delegate = self
        p.play()
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in
            guard player === self.player else { return }
            self.index += 1
            await self.playCurrent(self.generation)
        }
    }

    /// Microsoft's neural voices: Prabhat (Indian English, reads Roman Hinglish well) or Madhur (Hindi, for Devanagari).
    private nonisolated static func azureSynthesize(_ text: String, key: String, region: String) async -> Data? {
        let hindi = text.unicodeScalars.contains { (0x0900...0x097F).contains($0.value) }
        let voice = hindi ? "hi-IN-MadhurNeural" : "en-IN-PrabhatNeural"
        let lang = hindi ? "hi-IN" : "en-IN"
        let escaped = text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
        let ssml = """
        <speak version="1.0" xmlns="http://www.w3.org/2001/10/synthesis" xml:lang="\(lang)">\
        <voice name="\(voice)"><prosody rate="-4%">\(escaped)</prosody></voice></speak>
        """
        let host = region.isEmpty ? "centralindia" : region
        guard let url = URL(string: "https://\(host).tts.speech.microsoft.com/cognitiveservices/v1") else { return nil }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 20
        req.setValue(key, forHTTPHeaderField: "Ocp-Apim-Subscription-Key")
        req.setValue("application/ssml+xml", forHTTPHeaderField: "Content-Type")
        req.setValue("riff-24khz-16bit-mono-pcm", forHTTPHeaderField: "X-Microsoft-OutputFormat")
        req.setValue("HeyUC", forHTTPHeaderField: "User-Agent")
        req.httpBody = Data(ssml.utf8)
        guard let (data, resp) = try? await URLSession.shared.data(for: req) else { return nil }
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200, data.count > 100 else {
            Log.write("Azure voice failed: HTTP \(status)")
            return nil
        }
        return data
    }

    private nonisolated static func synthesize(_ text: String, apiKey: String, voice: String) async -> Data? {
        for model in ["gemini-3.8-flash-tts", "gemini-3.8-flash-lite-tts"] {
            let body: [String: Any] = [
                "contents": [["parts": [["text": text]]]],
                "generationConfig": ["responseModalities": ["AUDIO"],
                                     "speechConfig": ["voiceConfig": ["prebuiltVoiceConfig": ["voiceName": voice]]]],
            ]
            var req = URLRequest(url: URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(model):generateContent")!)
            req.httpMethod = "POST"
            req.timeoutInterval = 25
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
            req.httpBody = try? JSONSerialization.data(withJSONObject: body)
            guard let (data, resp) = try? await URLSession.shared.data(for: req), (resp as? HTTPURLResponse)?.statusCode == 200,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let part = (((json["candidates"] as? [[String: Any]])?.first?["content"] as? [String: Any])?["parts"] as? [[String: Any]])?.first,
                  let inline = part["inlineData"] as? [String: Any], let b64 = inline["data"] as? String,
                  let audio = Data(base64Encoded: b64) else { continue }
            let mime = inline["mimeType"] as? String ?? ""
            return mime.contains("wav") ? audio : wav(fromPCM: audio, rate: 24_000)
        }
        return nil
    }

    /// Raw 16-bit mono PCM → a WAV file in memory.
    private nonisolated static func wav(fromPCM pcm: Data, rate: UInt32) -> Data {
        var d = Data()
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        d.append(contentsOf: Array("RIFF".utf8)); u32(UInt32(36 + pcm.count)); d.append(contentsOf: Array("WAVE".utf8))
        d.append(contentsOf: Array("fmt ".utf8)); u32(16); u16(1); u16(1); u32(rate); u32(rate * 2); u16(2); u16(16)
        d.append(contentsOf: Array("data".utf8)); u32(UInt32(pcm.count)); d.append(pcm)
        return d
    }

    // MARK: Mac voice

    private func speakWithMac(_ text: String, voice: AVSpeechSynthesisVoice? = nil) {
        let u = AVSpeechUtterance(string: text)
        u.voice = voice ?? Self.bestMacVoice(for: text)
        u.rate = 0.48
        synth.speak(u)
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in if self.chunks.isEmpty { self.finish() } }
    }

    private func finish() {
        guard isReading else { return }
        isReading = false
        player = nil
        onChange?(false)
    }

    /// The nicest installed voice: Hindi for Devanagari text, Indian English otherwise; premium/enhanced first.
    static func bestMacVoice(for text: String) -> AVSpeechSynthesisVoice? {
        let hindi = text.unicodeScalars.contains { (0x0900...0x097F).contains($0.value) }
        let lang = hindi ? "hi-IN" : "en-IN"
        let voices = AVSpeechSynthesisVoice.speechVoices().filter { $0.language == lang }
        return voices.max { $0.quality.rawValue < $1.quality.rawValue } ?? AVSpeechSynthesisVoice(language: lang)
    }

    // MARK: Text

    /// Removes markdown and symbols that sound bad read aloud.
    static func speakable(_ s: String) -> String {
        var t = s
        t = t.replacingOccurrences(of: #"```[\s\S]*?```"#, with: " (code skipped) ", options: .regularExpression)
        t = t.replacingOccurrences(of: #"\[([^\]]+)\]\([^)]+\)"#, with: "$1", options: .regularExpression) // [text](link)
        t = t.replacingOccurrences(of: #"https?://\S+"#, with: "link", options: .regularExpression)
        t = t.replacingOccurrences(of: #"(?m)^\s*#{1,6}\s*"#, with: "", options: .regularExpression)
        t = t.replacingOccurrences(of: #"(?m)^\s*[-*•]\s+"#, with: "", options: .regularExpression)
        for sym in ["**", "__", "`", "|", "→", "·"] { t = t.replacingOccurrences(of: sym, with: sym == "→" ? " to " : " ") }
        t = t.replacingOccurrences(of: #"[ \t]+"#, with: " ", options: .regularExpression)
        // Headings and list lines get a pause after them.
        let lines = t.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return lines.map { line in
            guard let last = line.last, !".!?:;,।)".contains(last) else { return line }
            return line + "."
        }.joined(separator: "\n")
    }

    /// Short first piece (so it starts fast), then bigger pieces split at sentence ends.
    static func split(_ text: String) -> [String] {
        var sentences: [String] = []
        text.enumerateSubstrings(in: text.startIndex..., options: .bySentences) { s, _, _, _ in
            if let s = s?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty { sentences.append(s) }
        }
        if sentences.isEmpty { sentences = [text] }
        var chunks: [String] = []
        var current = ""
        for s in sentences {
            let limit = chunks.isEmpty ? 200 : 1500
            if !current.isEmpty, current.count + s.count > limit {
                chunks.append(current)
                current = ""
            }
            current += (current.isEmpty ? "" : " ") + s
        }
        if !current.isEmpty { chunks.append(current) }
        return chunks
    }
}

extension ScreenContext {
    /// All readable text in the front window, top to bottom (for "screen pe jo likha hai padh ke sunao").
    /// Everything readable in the front window, in document order (both panes of a split page, e.g. a LeetCode
    /// problem on the left and the code editor on the right). Used by task mode's read_page.
    static func pageText(limit: Int = 14_000) -> String {
        guard AXIsProcessTrusted(), let app = NSWorkspace.shared.frontmostApplication,
              app.bundleIdentifier != Bundle.main.bundleIdentifier else { return "" }
        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(axApp, 0.5)
        AXUIElementSetAttributeValue(axApp, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axApp, kAXFocusedWindowAttribute as CFString, &ref) == .success, let w = ref else { return "" }
        let skip: Set<String> = ["AXButton", "AXMenuButton", "AXPopUpButton", "AXToolbar", "AXMenuBar", "AXMenu", "AXCheckBox", "AXRadioButton"]
        var out = ""
        var visited = 0
        let start = Date()
        var stack: [(AXUIElement, Int)] = [(w as! AXUIElement, 0)]
        while let (e, depth) = stack.popLast(), visited < 20_000, Date().timeIntervalSince(start) < 2.5, out.count < limit {
            visited += 1
            var v: CFTypeRef?
            AXUIElementCopyAttributeValue(e, kAXRoleAttribute as CFString, &v)
            let role = v as? String ?? ""
            if skip.contains(role) { continue }
            if role == "AXStaticText" || role == "AXHeading" || role == "AXTextArea" || role == "AXTextField" {
                var val: CFTypeRef?
                AXUIElementCopyAttributeValue(e, kAXValueAttribute as CFString, &val)
                if let s = (val as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
                    let tag = role == "AXTextArea" ? "\n[editor/text box]\n" : (role == "AXHeading" ? "\n## " : "")
                    out += tag + s + (role == "AXStaticText" ? " " : "\n")
                    if role != "AXHeading" { continue }
                }
            }
            if ["AXGroup", "AXRow", "AXCell", "AXList", "AXParagraph"].contains(role), !out.hasSuffix("\n") { out += "\n" }
            var kids: CFTypeRef?
            if depth < 60, AXUIElementCopyAttributeValue(e, kAXChildrenAttribute as CFString, &kids) == .success, let arr = kids as? [AXUIElement] {
                for k in arr.reversed() { stack.append((k, depth + 1)) }
            }
        }
        // Squash runs of blank lines / spaces.
        let lines = out.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        var cleaned: [String] = []
        for l in lines where !(l.isEmpty && (cleaned.last?.isEmpty ?? true)) { cleaned.append(l) }
        return String(cleaned.joined(separator: "\n").prefix(limit))
    }

    static func visibleText(limit: Int = 12_000) -> String {
        guard AXIsProcessTrusted(), let app = NSWorkspace.shared.frontmostApplication,
              app.bundleIdentifier != Bundle.main.bundleIdentifier else { return "" }
        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(axApp, 0.5)
        AXUIElementSetAttributeValue(axApp, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axApp, kAXFocusedWindowAttribute as CFString, &ref) == .success, let w = ref else { return "" }
        let window = w as! AXUIElement
        let wf = frame(window)
        var pieces: [(CGRect, String)] = []
        // Controls hold UI words ("Copy", "Retry", "Share"), not content.
        let skip: Set<String> = ["AXButton", "AXMenuButton", "AXPopUpButton", "AXToolbar", "AXMenuBar", "AXTabGroup",
                                 "AXTextArea", "AXTextField", "AXSearchField", "AXComboBox", "AXCheckBox", "AXRadioButton"]
        var queue = [window]
        var head = 0
        let start = Date()
        while head < queue.count, head < 15_000, Date().timeIntervalSince(start) < 1.5 {
            let e = queue[head]; head += 1
            var v: CFTypeRef?
            AXUIElementCopyAttributeValue(e, kAXRoleAttribute as CFString, &v)
            let role = v as? String ?? ""
            if skip.contains(role) { continue }
            if role == "AXStaticText" || role == "AXHeading" {
                var val: CFTypeRef?
                AXUIElementCopyAttributeValue(e, kAXValueAttribute as CFString, &val)
                let f = frame(e)
                if let s = (val as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty,
                   f.height > 0, f.intersects(wf), f.minY > wf.minY + 30 { pieces.append((f, s)) }
                if role == "AXStaticText" { continue }
            }
            var kids: CFTypeRef?
            if AXUIElementCopyAttributeValue(e, kAXChildrenAttribute as CFString, &kids) == .success, let arr = kids as? [AXUIElement] {
                queue.append(contentsOf: arr)
            }
        }
        // Only the main column (where the long paragraphs are), not the sidebar or headers.
        let longest = pieces.sorted { $0.1.count > $1.1.count }.prefix(5)
        if let first = longest.first, first.1.count > 60 {
            let column = longest.filter { $0.1.count > 40 }.reduce(first.0) { $0.union($1.0) }.insetBy(dx: -30, dy: 0)
            pieces = pieces.filter { $0.0.midX > column.minX && $0.0.midX < column.maxX && $0.0.minX > column.minX - 10 }
        }
        // Keep reading order: rows top to bottom; words on the same line joined.
        let sorted = pieces.sorted { abs($0.0.minY - $1.0.minY) > 4 ? $0.0.minY < $1.0.minY : $0.0.minX < $1.0.minX }
        var out = ""
        var lastY: CGFloat = -1
        for (f, s) in sorted {
            out += (lastY >= 0 && abs(f.minY - lastY) <= 4 ? " " : "\n") + s
            lastY = f.minY
            if out.count > limit { break }
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
