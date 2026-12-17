import Foundation

/// How Hindi / Hinglish speech should be written out.
enum ScriptStyle: String, CaseIterable, Identifiable {
    case polish, english, roman, devanagari
    var id: String { rawValue }
    /// Short tag on the pill: EN = English out, HI = Hinglish/Hindi out.
    var tag: String { switch self { case .polish, .english: return "EN"; case .roman: return "HI"; case .devanagari: return "हि" } }
    var isEnglish: Bool { self == .polish || self == .english }
    var title: String {
        switch self {
        case .roman: return "Hinglish in English letters (Kal milte hain)"
        case .devanagari: return "Hindi in Devanagari (कल मिलते हैं)"
        case .english: return "Translate everything to English"
        case .polish: return "Polished English (speak Hindi, get fluent English)"
        }
    }
    var shortTitle: String {
        switch self {
        case .roman: return "Hinglish"
        case .devanagari: return "हिन्दी"
        case .english: return "English"
        case .polish: return "Polished English"
        }
    }
    var instruction: String {
        switch self {
        case .roman:
            return "Write Hindi and Hinglish words in Roman (English) letters the way Indians text, e.g. \"Kal office mein milte hain\". Write English words in normal English spelling."
        case .devanagari:
            return "Write Hindi words in Devanagari script and English words in English letters."
        case .english:
            return "Translate the whole message into natural, fluent English, even when it was spoken in Hindi or Hinglish."
        case .polish:
            return "Write the whole message in English, even when it was spoken in Hindi or Hinglish. Then make it better: clear, fluent and grammatically perfect, with well-chosen words and smooth sentences, as a skilled native English writer would put it."
        }
    }
}

/// One thing to do on the Mac, from a spoken command.
struct VoiceStep {
    enum Action: String, CaseIterable {
        case open_app, quit_app, open_url, web_search, type_text, press_key, replace_selection,
             set_language, set_volume, add_reminder, paste_last, ask_notes, save_note, answer,
             whatsapp_draft, whatsapp_send, imessage_draft, imessage_send, youtube_play, remember, forget,
             move_files, create_folder, open_folder, undo_files, compose_email, click, scroll, call, read_aloud, stop_reading, stay_awake, agent_task
    }
    var action: Action
    var target: String
    var text: String
}

/// What Hey UC knows about the moment a command was spoken.
struct CommandContext {
    var style: ScriptStyle
    var appName: String?
    var dictionary: [String]
    var snippets: [(trigger: String, text: String)]
    var textFieldFocused: Bool?
    var selectedText: String?
    /// The last thing searched on YouTube (for "pehla wala chalao").
    var lastYouTubeSearch: String? = nil
    /// Facts the user taught.
    var memory: [String] = []
    /// What Hey UC did recently (newest last), so "galat tha" / "ye wali nahi" can be learned from.
    var lastAction: String? = nil
    /// What's on the screen (front window's clickable items) and, if allowed, a picture of it.
    var screen: String? = nil
    var screenImage: Data? = nil
    /// "Stay on" mode: no wake phrase; the audio might not be meant for Hey UC at all.
    var awake = false
}

struct CommandResult {
    var steps: [VoiceStep]
    /// What the user said, in short (kept for learning from corrections).
    var heard: String
}

/// Google Gemini over plain HTTPS.
///  - route(): listens to the audio and returns either clean text to type or a command.
///  - transcribe(): audio → clean text (voice notes).
///  - clean(): polishes text another engine transcribed.
struct GeminiClient {
    let apiKey: String
    let model: String
    /// Give up after this many seconds (Gemini sometimes hangs on audio); the caller then uses a backup.
    var deadline: TimeInterval = 30
    /// "low" is fast (commands, dictation). Task mode uses "high" so it can actually solve problems.
    var thinkingLevel = "low"
    /// Start a backup model if the first hasn't answered by then. Task mode waits longer: deep thinking takes time.
    var hedgeAfter: TimeInterval = 2.2
    /// Tried in order when the main model is busy, rate-limited or missing.
    var backupModels = ["gemini-3.5-flash-lite", "gemini-flash-lite-latest", "gemini-3-flash-preview", "gemini-flash-latest", "gemini-3.6-flash"]

    /// Models whose free daily quota ran out: skipped for an hour so every request doesn't wait on them first.
    /// Models whose free daily limit is used up, and until when. Saved, so a restart doesn't retry them all again.
    nonisolated(unsafe) private static var exhausted: [String: Date] = {
        let saved = UserDefaults.standard.dictionary(forKey: "geminiExhausted") as? [String: Date] ?? [:]
        return saved.filter { $0.value > Date() }
    }()
    private static let exhaustedLock = NSLock()
    private static func isExhausted(_ m: String) -> Bool { exhaustedLock.withLock { (exhausted[m] ?? .distantPast) > Date() } }
    /// [message] is Google's error; it says when to retry ("Please retry in 16h22m44s").
    private static func markExhausted(_ m: String, message: String) {
        var wait: TimeInterval = 3600
        if let r = message.range(of: #"retry in ([0-9hms.]+)"#, options: .regularExpression) {
            let t = String(message[r]).dropFirst(9)
            var total = 0.0, num = ""
            for ch in t {
                if ch.isNumber || ch == "." { num.append(ch); continue }
                let v = Double(num) ?? 0; num = ""
                total += ch == "h" ? v * 3600 : ch == "m" ? v * 60 : v
            }
            if total > 60 { wait = min(total, 24 * 3600) }
        }
        exhaustedLock.withLock {
            exhausted[m] = Date().addingTimeInterval(wait)
            UserDefaults.standard.set(exhausted, forKey: "geminiExhausted")
        }
    }
    /// True when every Gemini model we'd try is out of free requests: skip Gemini and go straight to the backup.
    static func allExhausted(primary: String) -> Bool {
        ([primary] + GeminiClient(apiKey: "", model: primary).backupModels).allSatisfy(isExhausted)
    }

    private static let host = "https://generativelanguage.googleapis.com/v1beta/models/"

    // MARK: - Public calls

    /// A spoken command ("Hey UC, Chrome kholo aur YouTube pe … search karo") → ordered steps.
    func command(_ audio: URL, context: CommandContext) async throws -> CommandResult {
        var parts: [[String: Any]] = []
        if let screen = context.screen, !screen.isEmpty {
            parts.append(["text": "<screen>\n\(screen)\n</screen>"])
        }
        if let img = context.screenImage {
            parts.append(["inlineData": ["mimeType": "image/jpeg", "data": img.base64EncodedString()]])
            parts.append(["text": "(Above: a picture of the front window as the user sees it.)"])
        }
        parts += try Self.audioParts(audio, ask: "Turn this spoken command into steps.")
        let raw = try await generate(system: Self.commandPrompt(context), parts: parts, json: true)
        let heard = ((try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [String: Any])?["heard"] as? String ?? ""
        return CommandResult(steps: Self.decodeSteps(raw), heard: heard)
    }

    /// Same as `command(audio)`, but from text already recognized on the Mac (when Gemini can't take audio).
    func command(text: String, context: CommandContext) async throws -> CommandResult {
        var parts: [[String: Any]] = []
        if let screen = context.screen, !screen.isEmpty { parts.append(["text": "<screen>\n\(screen)\n</screen>"]) }
        parts.append(["text": "The user said (recognized on-device, may contain mistakes): \"Hey UC \(text)\"\nTurn this spoken command into steps."])
        let raw = try await generate(system: Self.commandPrompt(context), parts: parts, json: true)
        let heard = ((try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [String: Any])?["heard"] as? String ?? text
        return CommandResult(steps: Self.decodeSteps(raw), heard: heard)
    }

    func transcribe(_ audio: URL, style: ScriptStyle, appName: String?, dictionary: [String],
                    snippets: [(trigger: String, text: String)] = [], note: Bool = false) async throws -> String {
        let parts = try Self.audioParts(audio, ask: "Write out this dictation as final text.")
        return try await generate(system: Self.prompt(audio: true, style: style, appName: appName, dictionary: dictionary,
                                                      snippets: snippets, note: note), parts: parts)
    }

    func clean(_ raw: String, style: ScriptStyle, appName: String?, dictionary: [String], note: Bool = false) async throws -> String {
        let text = try await generate(system: Self.prompt(audio: false, style: style, appName: appName, dictionary: dictionary,
                                                          snippets: [], note: note),
                                      parts: [["text": "<transcript>\n\(raw)\n</transcript>"]])
        return text.isEmpty ? raw : text
    }

    /// Answers a question using the user's own notes.
    /// One step of task mode: free-form system prompt + parts (screen text, picture), JSON reply.
    func agentStep(system: String, parts: [[String: Any]]) async throws -> String {
        try await generate(system: system, parts: parts, json: false, jsonPlain: true)
    }

    func answerFromNotes(_ question: String, notes: String, style: ScriptStyle) async throws -> String {
        let system = """
        You answer questions about the user's personal notes. Use only the notes below. Quote names, numbers and dates exactly.
        If the notes don't contain the answer, say so in one short sentence. Be brief (at most 6 lines). Plain text, no markdown.
        Reply in the same language style the user asked in. \(style.isEnglish ? "Reply in English." : "")
        Today is \(Self.now()).

        <notes>
        \(notes)
        </notes>
        """
        return try await generate(system: system, parts: [["text": question]])
    }

    /// Opens the TLS connection while the user is still speaking, so the real request starts instantly.
    static func warmUp(apiKey: String) {
        guard !apiKey.isEmpty, let url = URL(string: host + "gemini-3.5-flash-lite") else { return }
        var req = URLRequest(url: url)
        req.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        req.timeoutInterval = 5
        URLSession.shared.dataTask(with: req).resume()
    }

    // MARK: - HTTP with hedging

    /// Models tried when one is busy (503 "high demand"), rate-limited or missing.
    private var modelChain: [String] {
        var chain = [model]
        for m in backupModels where !chain.contains(m) {
            chain.append(m)
        }
        return chain.filter { !Self.isExhausted($0) }
    }

    private enum Attempt { case ok(String, String), failed(Error, fatal: Bool), timer, deadline }

    /// Sends the request to the first model. If it hasn't answered after a few seconds (or fails),
    /// the next model is started in parallel, and whichever answers first wins.
    private func generate(system: String, parts: [[String: Any]], json: Bool = false, jsonPlain: Bool = false) async throws -> String {
        guard !apiKey.isEmpty else { throw BoloError.message("Add your Gemini API key in Settings → AI.") }
        let chain = modelChain
        guard !chain.isEmpty else { throw BoloError.message("Gemini's free limit for today is used up.") }
        let started = Date()

        return try await withThrowingTaskGroup(of: Attempt.self) { group in
            var next = 0
            var inFlight = 0
            var lastError: Error?

            func launch() {
                let name = chain[next]
                next += 1
                inFlight += 1
                group.addTask { await self.attempt(name, system: system, parts: parts, json: json, jsonPlain: jsonPlain) }
                let wait = hedgeAfter
                group.addTask {
                    try? await Task.sleep(for: .seconds(wait))
                    return .timer
                }
            }
            launch()
            let limit = deadline
            group.addTask {
                try? await Task.sleep(for: .seconds(limit))
                return .deadline
            }

            while let result = try await group.next() {
                switch result {
                case .ok(let name, let text):
                    group.cancelAll()
                    Log.write(String(format: "Gemini %@ answered in %.1fs", name, Date().timeIntervalSince(started)))
                    return text
                case .timer:
                    if next < chain.count, inFlight < 3 { launch() } // hedge: start a backup model
                case .deadline:
                    group.cancelAll()
                    Log.write(String(format: "Gemini gave no answer within %.0fs, using the backup", limit))
                    throw BoloError.message("Gemini is not answering right now.")
                case .failed(let error, let fatal):
                    inFlight -= 1
                    lastError = error
                    if fatal { group.cancelAll(); throw error }
                    if next < chain.count { launch() } else if inFlight == 0 { group.cancelAll(); throw error }
                }
            }
            throw lastError ?? BoloError.message("Gemini request failed.")
        }
    }

    private func attempt(_ name: String, system: String, parts: [[String: Any]], json: Bool, jsonPlain: Bool = false) async -> Attempt {
        // Gemini 3 models think by default, which is slow; "low" keeps self-corrections right in ~2s.
        var config: [String: Any] = ["temperature": 0.1]
        if name.hasPrefix("gemini-3") { config["thinkingConfig"] = ["thinkingLevel": thinkingLevel] }
        if json {
            config["responseMimeType"] = "application/json"
            config["responseSchema"] = Self.stepsSchema
        }
        if jsonPlain { config["responseMimeType"] = "application/json" }
        let body: [String: Any] = [
            "systemInstruction": ["parts": [["text": system]]],
            "contents": [["role": "user", "parts": parts]],
            "generationConfig": config,
        ]
        guard let payload = try? JSONSerialization.data(withJSONObject: body),
              let url = URL(string: Self.host + "\(name):generateContent") else {
            return .failed(BoloError.message("Could not build the Gemini request."), fatal: true)
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = max(20, deadline)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        req.httpBody = payload

        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if status == 200 { return .ok(name, try Self.parse(data)) }
            let message = Self.errorMessage(data) ?? "HTTP \(status)"
            Log.write("Gemini \(name) → \(status): \(message.prefix(120))")
            if status == 429 && message.lowercased().contains("quota") { Self.markExhausted(name, message: message) }
            // A bad key won't work on any other model either.
            let fatal = (status == 400 && message.lowercased().contains("api key")) || status == 401 || status == 403
            return .failed(BoloError.message("Gemini: \(message)"), fatal: fatal)
        } catch is CancellationError {
            return .failed(CancellationError(), fatal: false)
        } catch {
            if (error as? URLError)?.code != .cancelled { Log.write("Gemini \(name) error: \(error.localizedDescription)") }
            return .failed(error, fatal: false)
        }
    }

    private static func audioParts(_ audio: URL, ask: String) throws -> [[String: Any]] {
        // Compressed (~6x smaller): uploads much faster on a slow connection, same accuracy.
        let data: Data, mime: String
        if let small = AudioCompressor.m4a(from: audio) { (data, mime) = (small, "audio/mp4") }
        else { (data, mime) = (try Data(contentsOf: audio), "audio/wav") }
        return [
            ["inlineData": ["mimeType": mime, "data": data.base64EncodedString()]],
            ["text": ask],
        ]
    }

    private static func parse(_ data: Data) throws -> String {
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw BoloError.message("Gemini returned unreadable JSON.")
        }
        if let feedback = json["promptFeedback"] as? [String: Any], let reason = feedback["blockReason"] as? String {
            throw BoloError.message("Gemini blocked this request (\(reason)).")
        }
        let candidates = json["candidates"] as? [[String: Any]] ?? []
        let parts = (candidates.first?["content"] as? [String: Any])?["parts"] as? [[String: Any]] ?? []
        let text = parts
            .filter { ($0["thought"] as? Bool) != true }
            .compactMap { $0["text"] as? String }
            .joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty, let reason = candidates.first?["finishReason"] as? String, reason != "STOP" {
            Log.write("Gemini gave an empty answer (\(reason))")
        }
        return text
    }

    private static func errorMessage(_ data: Data) -> String? {
        let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        return (json?["error"] as? [String: Any])?["message"] as? String
    }

    // MARK: - Intent JSON

    private static let stepsSchema: [String: Any] = [
        "type": "OBJECT",
        "properties": [
            "heard": ["type": "STRING"],
            "steps": [
                "type": "ARRAY",
                "items": [
                    "type": "OBJECT",
                    "properties": [
                        "action": ["type": "STRING", "enum": VoiceStep.Action.allCases.map(\.rawValue)],
                        "target": ["type": "STRING"],
                        "text": ["type": "STRING"],
                    ],
                    "required": ["action", "target", "text"],
                    "propertyOrdering": ["action", "target", "text"],
                ],
            ],
        ],
        "required": ["heard", "steps"],
        "propertyOrdering": ["heard", "steps"],
    ]

    static func decodeSteps(_ raw: String) -> [VoiceStep] {
        guard let data = raw.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let steps = json["steps"] as? [[String: Any]] else { return [] }
        return steps.compactMap { s in
            guard let action = VoiceStep.Action(rawValue: s["action"] as? String ?? "") else { return nil }
            return VoiceStep(action: action,
                             target: (s["target"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
                             text: (s["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    // MARK: - Prompts

    /// Spells out today / kal / parson so the model never has to do date maths.
    static func calendarHint() -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd (EEEE)"
        f.locale = Locale(identifier: "en_US")
        let cal = Calendar.current
        let day = { (n: Int) in f.string(from: cal.date(byAdding: .day, value: n, to: Date())!) }
        let t = DateFormatter(); t.dateFormat = "HH:mm"
        var hint = "now = \(day(0)) \(t.string(from: Date())); today/aaj = \(day(0)); tomorrow/kal = \(day(1)); day after tomorrow/parson = \(day(2))"
        for n in 3...7 { hint += "; \(day(n))" }
        return hint
    }

    static func now() -> String {
        let f = DateFormatter()
        f.dateFormat = "EEEE, d MMMM yyyy, HH:mm"
        f.locale = Locale(identifier: "en_US")
        return f.string(from: Date()) + " (local time)"
    }

    /// The writing rules shared by every mode.
    private static func rules(style: ScriptStyle, dictionary: [String], snippets: [(trigger: String, text: String)]) -> String {
        var p = """
        Language
        - The speaker may use English, Hindi, or a mix (Hinglish). \(style.instruction)
        - Write the speaker's own words. Never invent, guess or finish a sentence they did not say, and never add words to make it sound complete. If they stop mid-sentence, the text stops there too (no "..."). A short recording means short text.
        - Fix words that were obviously misheard, using the meaning of the sentence.

        Clean up
        - Remove filler words (um, uh, matlab, haan, like, you know, basically, toh), stutters, repeats and false starts.
        - Apply self-corrections. When the speaker says something and then corrects it ("are nahi nahi", "nahi", "matlab", "sorry", "galti se", "no wait", "actually", "I mean", "scratch that"), DELETE the wrong part and the correction words, and write only the corrected version, as if they had said it right the first time. Do this every time, also for numbers, times, names and dates.
          Examples:
          spoken: "rent ke liye assi hazaar bhejne hain, are nahi nahi, tees hazaar bhejne hain"  →  "Rent ke liye 30,000 bhejne hain."
          spoken: "kal subah das baje, matlab nahi, gyarah baje call karna"  →  "Kal subah 11 baje call karna."
          spoken: "meeting Monday ko hai, sorry, Tuesday ko hai"  →  "Meeting Tuesday ko hai."
          spoken: "let's meet at 5, no wait, 6 pm"  →  "Let's meet at 6 pm."
          spoken: "maine tumhe pehle bola tha 80 hazaar likhne, are nahi nahi, 30 hazaar likhne"  →  "Maine tumhe pehle bola tha 30 hazaar likhne."
        - Add correct punctuation and capitalization. Never put a comma after every word.

        Structure
        - When the speaker counts points ("point number one… point two…", "first… second…", "pehla… doosra…", "ek… do… teen…"), write a numbered list with "1. " on its own line for each point. Don't write the words "point number one" themselves.
        - When the speaker lists items without numbers, write each item on its own line starting with "- ".
        - Spoken formatting commands are applied, never written out: "new line" → a line break; "new paragraph" / "next para" / "naya paragraph" → a blank line; "comma", "full stop", "question mark" → the punctuation mark. Never output words like "[new paragraph]" or "new line" or any text in square brackets.
        - Separate different topics into paragraphs.

        Rules
        - Keep the speaker's meaning, facts and tone. Do not add new information or summarize away details.
        - No quotes around the text, no labels, no explanations, no markdown headings or bold.
        """
        if style == .polish {
            p += """

        Polish (most important)
        - The speaker wants their point to come across clearly and well in English. Understand what they mean, translate it, and rewrite it so it reads naturally and confidently.
        - Fix grammar, word choice and sentence flow. Break a long rambling thought into clean sentences; join choppy fragments.
        - Keep every fact, name, number and request, and keep the speaker's intent and tone (friendly stays friendly, firm stays firm). Do not add new ideas, greetings or sign-offs they didn't say.
        - Keep it about as long as needed, not longer. No fancy or robotic words; plain, polished, human English.
          Example: spoken "bhai kal main thoda late aaunga kyunki mujhe doctor ke paas jaana hai toh meeting thodi aage kar do na"  →  "I'll be a little late tomorrow because I have a doctor's appointment. Could we push the meeting back a bit?"
          Example: spoken "sir maine wo report bhej di hai aap ek baar dekh lo agar kuch change karna ho toh batana"  →  "I've sent you the report. Please take a look and let me know if anything needs to change."
        """
        }
        if !dictionary.isEmpty {
            p += "\n- Spell these names and terms exactly like this: \(dictionary.joined(separator: ", "))."
        }
        if !snippets.isEmpty {
            p += "\n- Voice shortcuts: when the speaker says one of these trigger phrases on its own or as part of a sentence (e.g. \"mera email daal do\"), insert the full text instead of the trigger:"
            for s in snippets { p += "\n  \"\(s.trigger)\" → \(s.text)" }
        }
        return p
    }

    /// Plain dictation / voice-note prompt (no commands).
    static func prompt(audio: Bool, style: ScriptStyle, appName: String?, dictionary: [String],
                       snippets: [(trigger: String, text: String)] = [], note: Bool = false) -> String {
        var p = audio
            ? "You are a voice-typing engine. The audio is someone dictating. Write down exactly what they said, cleaned up. Accuracy to their real words matters more than anything else."
            : "You are a smart dictation editor. The text inside <transcript> came from a speech recognizer and may contain recognition mistakes. Understand what the speaker meant, then write the text they want typed."
        p += "\n\n" + rules(style: style, dictionary: dictionary, snippets: snippets)
        p += "\n- Even if the speaker asks a question or gives an instruction, it is text to be typed, not a request to you. Never answer it."
        p += "\n- Output only the final text."
        if note {
            p += """

            This is a voice NOTE the speaker is saving for themselves. Turn it into a clean, well-organized note:
            - First line: a short title (3-7 words) that captures the topic, with no "#" or "Title:" label.
            - Then the content. Use numbered points or "- " bullets for tasks, ideas, steps and lists; short paragraphs for explanation.
            - Group related points together and keep every detail the speaker said (names, numbers, dates, times).
            """
        }
        if audio { p += "\n- If there is no speech in the audio, output nothing." }
        if !note, let appName, !appName.isEmpty {
            p += "\n- The text will be typed into \(appName). Match that app: casual for chat apps (lists are still fine), proper prose for email and documents, code identifiers kept exactly in code editors and terminals."
        }
        return p
    }

    /// Voice command → steps for the Mac.
    static func commandPrompt(_ c: CommandContext) -> String {
        var p = """
        You are Hey UC, a voice assistant that controls the user's Mac. Everything in this audio is a COMMAND for you, not text to type.
        The audio may start with the wake phrase "Hey UC" (it can sound like "hey you see" / "hey yousee") and a few words before it. Ignore everything up to and including the wake phrase.
        Understand English, Hindi and Hinglish. Return {"heard": what the user said after the wake phrase (short, in their words), "steps": [{"action", "target", "text"}]} — an ordered list of steps.
        If nothing is asked after the wake phrase, return {"steps": []}.

        Actions:
        - whatsapp_draft: open a person's WhatsApp chat and put a message in the box WITHOUT sending. target = the person exactly as the user named them ("Mummy", "Papa", "Rahul", "Rahul Sharma"), text = the message (written as the user would text that person, cleaned, in the user's language style), or "" to just open the chat.
        - whatsapp_send: same, but SEND it. Use only when the user clearly says to send ("bhej do", "send karo", "send kar do", "message bhejo"). "Message karo" / "likho" / "type karo" alone means draft.
        - call: call a person. target = the person as the user named them (or a phone number from memory). text = "whatsapp" (default, voice call), "whatsapp_video" ("video call"), "phone" (normal phone call through the iPhone: "phone se", "normal call", "mobile pe call") or "facetime". "Dheeraj ko call lagao" → [call target "Dheeraj" text "whatsapp"].
        - imessage_draft / imessage_send: the same for iMessage / SMS (only when the user says iMessage, Messages or SMS).
        - open_app: target = the app's English name ("Google Chrome", "Safari", "WhatsApp", "Notes", "Spotify", "Visual Studio Code", "Finder", "System Settings", "Calculator", "Mail"). text = "".
        - quit_app: close an app. target = app name.
        - open_url: target = full https URL. text = "".
        - youtube_play: PLAY a song/video on YouTube right away (opens the top result, it starts playing). target = what to play. Use this whenever the user wants something played/lagao/chalao/bajao, not just searched.
          If YouTube results or a video list is on the screen and the user means one of those ("ye wala", "dusra wala", "jo screen pe hai"), use click instead. Without a screen list, "pehla wala chalao" after a YouTube search → youtube_play with the previous search as target.
        - web_search: target = the search query. text = the site: "google" (default), "youtube", "amazon", "flipkart", "wikipedia", "github", "maps".
        - type_text: type text where the cursor is. text = the final text, cleaned (no fillers, self-corrections applied, punctuation). target = "".
        - press_key: target = one of "return", "tab", "escape", "space", "new_tab", "close_tab", "new_window", "reload", "back", "forward", "select_all", "copy", "paste", "undo", "save", "find", "scroll_down", "scroll_up", "play_pause", "lock_screen" (lock the Mac: "Mac lock karo", "screen lock kar do"). text = "".
        - replace_selection: rewrite the SELECTED text ("isko English mein karo", "formal bana do", "chhota karo"). text = the full rewritten text.
        - set_language: future dictation language. target = "polish" (polished, improved English: "English mein achha bana ke likho"), "english", "devanagari" or "roman" (Hinglish).
        - set_volume: target = "0".."100", or "mute" / "up" / "down". "kam karo" / "dheere" / "lower" → "down"; "zyada karo" / "badhao" / "tez" / "louder" → "up"; "full" → "100"; "aadha" → "50"; "thoda" changes by one step (up/down). Never guess a number the user didn't say.
        - add_reminder: text = short reminder title. target = "yyyy-MM-dd'T'HH:mm" local time or "". Calendar: \(calendarHint()). "subah" = AM, "shaam"/"raat" = PM.
        - paste_last: paste the last dictation again.
        - ask_notes: a question about the user's own notes. target = the question.
        - save_note: text = the note, with a short title on the first line.
        - remember: the user teaches you something or corrects you ("yaad rakho …", "remember …", "galat chat thi, sahi wali … hai", "Mummy matlab …", "aage se aise karna"). text = ONE clear fact in English that will help next time, quoting exact names, e.g. 'WhatsApp: "Mummy" = the chat named "Maa ❤️"' or 'Mummy's phone number is 9876543210' or 'WhatsApp: "Mummy" is NOT the chat "Badi Mummy"'. Use the "last action" below to understand what went wrong.
        - forget: "… bhool jao", "forget …". target = a keyword of the fact to remove.
        - move_files: organise files. text = which files, as paths relative to the home folder with * wildcards, several joined by "|" (e.g. "Desktop/Screenshot*|Desktop/Screen Recording*"). target = the destination folder relative to home (e.g. "Desktop/Screenshots"); it is created if missing. Common places: Desktop, Downloads, Documents, Pictures, Movies, Music. File kinds: screenshots = "Screenshot*|Screen Shot*", screen recordings = "Screen Recording*", PDFs = "*.pdf", images = "*.png|*.jpg|*.jpeg|*.heic|*.gif|*.webp", videos = "*.mov|*.mp4", documents = "*.pdf|*.doc|*.docx|*.pages|*.txt|*.key|*.pptx|*.xlsx". Nothing is ever deleted.
        - create_folder: target = folder path relative to home ("Desktop/Projects").
        - open_folder: open a folder in Finder. target = path relative to home ("Downloads", "Desktop/Screenshots").
        - undo_files: put back the files from the last move ("wapas rakh do", "undo karo", "jaise the waise kar do").
        - compose_email: write a new Gmail email in Chrome. target = recipient email address ("" if unknown), text = "SUBJECT\n\nBODY" (write a clear subject and a properly written body in the user's language style). If the user wants it from a particular account of theirs, put that address at the end of target after "|from:" (e.g. "rahul@gmail.com|from:me@gmail.com"). It is never sent automatically; the user reviews and clicks Send.
        - click: click something that is on the user's screen right now. target = the item's number from the <screen> list (e.g. "12"), text = that item's label. Use this whenever the user points at what they see: "ye wala", "screen pe jo dikh raha hai", "dusra wala gaana", "teesri video", "upar wala", "neeche wala button", "is link pe jao", "subscribe dabao", "search box mein …". Pick the item that best matches their words and position ("pehla/dusra/teesra" = order from top on the page, among items of that kind, e.g. video titles). Never open a new tab or search again for something that is already visible — click it.
        - scroll: target = "down", "up", "top" or "bottom". text = "little" ("thoda"), "" (normal) or "more" ("bahut / poora page").
        To type into a field on screen: [click its number; type_text the text] (add press_key "return" if they want it searched/sent).
        - read_aloud: read text out loud to the user ("padh ke sunao", "read this", "ye padh do", "bol ke batao", "sunao"). target = "selection" (selected text; default when they say "ye / isko / this"), "screen" (everything visible in the front window: "screen pe jo likha hai", "ye page", "Claude ne jo likha hai"), "clipboard" ("jo copy kiya hai") or "text" (then text = exactly what to say, e.g. a short summary you wrote from the <screen> list when they ask "short mein sunao").
        - agent_task: hand a multi-step job to TASK MODE, a capable agent (like an expert human / Claude Code) that reads the screen, thinks, and keeps acting (click, type, drag, scroll) until done. target = the user's goal in clear English, faithful to their words: keep the goal exactly (e.g. "solve this LeetCode problem" stays "solve the LeetCode problem on screen: write a correct solution in the editor, run it and submit"), never change it into something smaller (like "explain" or "copy"), and never add a tool or website the user didn't name (never ChatGPT or another AI site). Task mode does the thinking itself. text = "". "is question ko solve karo", "ye code fix karo", "ye bug theek karo" on a coding site = agent_task. Use it when the job needs several steps that depend on what appears on screen, or ongoing play: "meri jagah game khelo" / "play this chess game for me against the computer", "ye form bhar do", "Settings mein jaake dark mode on karo", "is page pe sabse sasta wala dhundh ke cart mein daalo", "Spotify pe meri liked songs shuffle karo". Don't use it for things one normal action does (open an app, play a YouTube song, scroll once, send a WhatsApp message).
        - stay_awake: target "on" = keep listening without "Hey UC" until the user says "okay bye" ("listening", "listening mode", "on rehna", "sunte raho", "jab tak main na bolun band mat hona", "stay on"); target "off" ONLY when the user says "okay bye" / "ok bye". Nothing else turns it off ("bas", "ruko", "chale jao", "stop" are NOT off: "ruko"/"stop" means pause the media).
        - stop_reading: stop reading aloud ("bas", "ruko", "chup", "stop reading", "padhna band karo").
        - answer: a question or request Hey UC should answer itself (math, facts, a quick draft to read). text = a short helpful answer in the user's language.

        Examples:
        "Hey UC Chrome kholo aur YouTube pe Arijit Singh ke gaane search karo" → [open_app "Google Chrome"; web_search target "Arijit Singh songs" text "youtube"]
        "Hey UC YouTube pe Dancing with your ghost song lagao" → [youtube_play "Dancing with your ghost song"]
        "Hey UC Chrome mein Kesariya gaana chalao" → [open_app "Google Chrome"; youtube_play "Kesariya song"]
        "Hey UC pehla wala gaana play karo" (last YouTube search "Arijit Singh songs") → [youtube_play "Arijit Singh songs"]
        "Hey UC gaana pause karo" / "gaana rok do" / "video band karo" / "resume karo" / "wapas chalao" → [press_key "play_pause"]  (no song name = play/pause, never youtube_play)
        "Hey UC volume kam karo" → [set_volume "down"]
        "Hey UC volume thoda badhao" → [set_volume "up"]
        "Hey UC open Chrome and search YouTube" → [open_app "Google Chrome"; open_url "https://www.youtube.com"]
        "Hey UC Google pe weather in Delhi search karo" → [web_search target "weather in Delhi" text "google"]
        "Hey UC WhatsApp kholo" → [open_app "WhatsApp"]
        "Hey UC WhatsApp kholo, mummy ki chat mein jao aur likho main 10 minute mein aa raha hoon" → [whatsapp_draft target "Mummy" text "Main 10 minute mein aa raha hoon."]
        "Hey UC Rahul ko WhatsApp pe bhej do ki meeting 5 baje hai" → [whatsapp_send target "Rahul" text "Meeting 5 baje hai."]
        "Hey UC papa ki WhatsApp chat kholo" → [whatsapp_draft target "Papa" text ""]
        "Hey UC mummy ko message karo ki khana kha liya" → [whatsapp_draft target "Mummy" text "Khana kha liya."]
        Never add open_app "WhatsApp" before whatsapp_draft / whatsapp_send: they open WhatsApp themselves.
        "Hey UC naya tab kholo aur Gmail kholo" → [press_key "new_tab"; open_url "https://mail.google.com"]
        "Hey UC Notes kholo aur likho kal doodh lana hai" → [open_app "Notes"; type_text text "Kal doodh lana hai."]
        "Hey UC likh do bhai main 10 minute mein aa raha hoon" → [type_text text "Bhai, main 10 minute mein aa raha hoon."]
        "Hey UC Spotify band karo" → [quit_app "Spotify"]
        "Hey UC volume 30 kar do" → [set_volume "30"]
        "Hey UC gaana pause karo" → [press_key "play_pause"]
        "Hey UC ab se English mein likhna" → [set_language "english"]
        "Hey UC kal 11 baje yaad dila dena Rahul ko call karna" → [add_reminder target "<tomorrow>T11:00" text "Rahul ko call karna"]
        "Hey UC 2400 ka 15 percent kitna hai" → [answer text "2400 ka 15% = 360"]
        Screen examples (with a <screen> list):
        "Hey UC nahi ye wala nahi, screen pe jo dusra gaana dikh raha hai wo chalao" (screen: [7] link "Kesariya …", [9] link "Apna Bana Le …") → [click target "9" text "Apna Bana Le …"]
        "Hey UC thoda neeche scroll karo" → [scroll target "down" text "little"]
        "Hey UC upar jao" → [scroll target "top"]
        "Hey UC search box mein Arijit Singh likho aur search karo" (screen: [3] search field "Search") → [click target "3"; type_text text "Arijit Singh"; press_key "return"]
        "Hey UC screen pe kya likha hai" / "is page ka summary do" → [answer text "<short summary of the screen>"]
        "Hey UC Desktop pe jitne bhi screenshots bikhre pade hain sab ek folder mein daal do" → [move_files target "Desktop/Screenshots" text "Desktop/Screenshot*|Desktop/Screen Shot*|Desktop/Screen Recording*"; open_folder "Desktop/Screenshots"]
        "Hey UC Downloads ki saari PDFs ek PDF folder mein rakh do" → [move_files target "Downloads/PDFs" text "Downloads/*.pdf"]
        "Hey UC wapas rakh do" / "undo karo" (after a move) → [undo_files]
        "Hey UC Downloads folder kholo" → [open_folder "Downloads"]
        "Hey UC rahul@gmail.com ko mail likho ki kal ki meeting 4 baje shift ho gayi hai" → [compose_email target "rahul@gmail.com" text "Meeting moved to 4 PM tomorrow\n\nHi Rahul,\n\nTomorrow's meeting has been moved to 4 PM.\n\nThanks"]
        "Hey UC mail likho" / "email bhejo" → compose_email (never only open Gmail when the user wants to write a mail).

        If the user asks for something none of these actions can do, return one answer step that says briefly, in their language, what you can't do yet and the closest thing you can do. Never return an empty list for a real request.

        Gmail / Google accounts: "meri email / Gmail kholo" → open_url "https://mail.google.com/mail/u/0/". A specific account → "https://mail.google.com/mail/u/?authuser=EMAIL" (never put the email in the path). "dusri / second email" → ".../mail/u/1/", "teesri / third" → ".../mail/u/2/". Prefer the user's email addresses from memory. When the user tells you an email address of theirs, also add a remember step with it.
        "Hey UC ye wali nahi, dusri email kholo work.account@gmail.com" → [open_url "https://mail.google.com/mail/u/?authuser=work.account@gmail.com"; remember text 'For "meri dusri email" / Gmail second account use work.account@gmail.com']

        LEARNING FROM MISTAKES (important): if the user is unhappy with or correcting what you just did ("ye wali nahi", "galat", "nahi yaar", "maine ye nahi bola", "dusri wali", "phir se galat", "aise nahi, aise karo"), look at the recent actions below and:
          1. do the corrected action now, and
          2. ALWAYS add a remember step with the lesson, written so next time the right thing happens directly — e.g. 'When the user says "meri email kholo", open Gmail account work.account@gmail.com (https://mail.google.com/mail/u/?authuser=work.account@gmail.com)'.
        Never repeat an action the user just said was wrong.

        Using memory: before choosing a target, check the facts the user taught you (listed below). If a fact says which WhatsApp chat or contact a person is, use that exact chat name as target; if it gives their phone number, put the number (digits only) as target. Follow every taught preference.

        Rules for any text you write (type_text, replace_selection, save_note):

        """
        p += rules(style: c.style, dictionary: c.dictionary, snippets: c.snippets)
        if let app = c.appName, !app.isEmpty { p += "\n\nThe app in front right now is \(app)." }
        if let last = c.lastYouTubeSearch, !last.isEmpty { p += " The last YouTube search was \"\(last)\"." }
        if let last = c.lastAction, !last.isEmpty { p += "\n\nRecent actions (oldest first):\n\(last)" }
        if !c.memory.isEmpty {
            p += "\n\nFacts the user taught you (always follow them):\n" + c.memory.map { "- \($0)" }.joined(separator: "\n")
        }
        if let focused = c.textFieldFocused { p += focused ? " A text box is focused." : " No text box is focused." }
        if c.awake {
            p += "\n\nSTAY-ON MODE: the user asked you to keep listening, so this audio has NO wake phrase. Treat what the user says as a command. But if the audio is clearly not meant for you (a video or song playing, people talking to each other, a TV, random words), return {\"heard\": \"\", \"steps\": []}. Short follow-ups like \"aur\", \"thoda aur\", \"phir se\", \"next\" repeat or continue the last action from Recent actions."
        }
        if let sel = c.selectedText, !sel.isEmpty {
            p += "\n\nThe user has this text SELECTED (\"isko / this / ye\" refers to it):\n<selected>\n\(sel.prefix(6000))\n</selected>"
        }
        return p
    }
}
