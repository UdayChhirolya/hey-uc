import AppKit
import Combine

/// Which key you hold down to dictate.
enum HotkeyChoice: String, CaseIterable, Identifiable {
    case fn, rightOption, rightCommand
    var id: String { rawValue }

    var title: String {
        switch self {
        case .fn: return "Fn / 🌐 Globe"
        case .rightOption: return "Right Option ⌥"
        case .rightCommand: return "Right Command ⌘"
        }
    }

    /// Virtual key codes from <HIToolbox/Events.h>.
    var keyCode: UInt16 {
        switch self {
        case .fn: return 63          // kVK_Function
        case .rightOption: return 61 // kVK_RightOption
        case .rightCommand: return 54 // kVK_RightCommand
        }
    }

    var shortName: String {
        switch self {
        case .fn: return "Fn"
        case .rightOption: return "Right ⌥"
        case .rightCommand: return "Right ⌘"
        }
    }

    var flag: NSEvent.ModifierFlags {
        switch self {
        case .fn: return .function
        case .rightOption: return .option
        case .rightCommand: return .command
        }
    }
}

/// Speech-to-text backend.
enum EngineChoice: String, CaseIterable, Identifiable {
    case gemini, offline, apple, whisperAPI
    var id: String { rawValue }
    var title: String {
        switch self {
        case .gemini: return "Gemini AI (best for Hindi / Hinglish)"
        case .offline: return "Offline: Apple on-device speech + Apple AI (no internet)"
        case .apple: return "Apple on-device (free, private)"
        case .whisperAPI: return "Whisper API (Groq / OpenAI)"
        }
    }
}

/// Which AI polishes text from the Apple / Whisper engines. (The Gemini engine already returns clean text.)
enum AIProvider: String, CaseIterable, Identifiable {
    case gemini, apple, claude, off
    var id: String { rawValue }
    var title: String {
        switch self {
        case .gemini: return "Gemini"
        case .apple: return "Apple on-device AI (offline)"
        case .claude: return "Claude"
        case .off: return "Off (basic offline cleanup)"
        }
    }
}

/// All user preferences. Plain values live in UserDefaults; API keys live in the Keychain.
final class Settings: ObservableObject {
    static let shared = Settings()
    private let d = UserDefaults.standard

    @Published var hotkey: HotkeyChoice { didSet { d.set(hotkey.rawValue, forKey: "hotkey") } }
    @Published var engine: EngineChoice { didSet { d.set(engine.rawValue, forKey: "engine") } }
    /// BCP-47 locale, e.g. "en-IN", "hi-IN". Empty = auto (Whisper only).
    @Published var language: String { didSet { d.set(language, forKey: "language") } }

    @Published var whisperBaseURL: String { didSet { d.set(whisperBaseURL, forKey: "whisperBaseURL") } }
    @Published var whisperModel: String { didSet { d.set(whisperModel, forKey: "whisperModel") } }
    @Published var whisperKey: String { didSet { Keychain.set(whisperKey, for: "whisperKey") } }

    @Published var aiProvider: AIProvider { didSet { d.set(aiProvider.rawValue, forKey: "aiProvider") } }
    @Published var scriptStyle: ScriptStyle { didSet { d.set(scriptStyle.rawValue, forKey: "scriptStyle") } }
    @Published var geminiModel: String { didSet { d.set(geminiModel, forKey: "geminiModel") } }
    @Published var azureSpeechKey: String { didSet { Keychain.set(azureSpeechKey.trimmingCharacters(in: .whitespacesAndNewlines), for: "azureSpeechKey") } }
    @Published var azureRegion: String { didSet { d.set(azureRegion.trimmingCharacters(in: .whitespaces).lowercased(), forKey: "azureRegion") } }
    @Published var geminiKey: String { didSet { Keychain.set(geminiKey.trimmingCharacters(in: .whitespacesAndNewlines), for: "geminiKey") } }
    @Published var claudeModel: String { didSet { d.set(claudeModel, forKey: "claudeModel") } }
    @Published var anthropicKey: String { didSet { Keychain.set(anthropicKey, for: "anthropicKey") } }

    /// Custom words / names, one per line. Fed to the recognizer and to the cleanup prompt.
    @Published var dictionary: String { didSet { d.set(dictionary, forKey: "dictionary") } }
    @Published var sounds: Bool { didSet { d.set(sounds, forKey: "sounds") } }

    @Published var showBar: Bool { didSet { d.set(showBar, forKey: "showBar") } }

    /// Voice shortcuts, one per line: "trigger = text to insert".
    @Published var snippets: String { didSet { d.set(snippets, forKey: "snippets") } }
    /// Let Hey UC notice spoken commands ("Chrome khol do") without the command key.
    @Published var autoCommands: Bool { didSet { d.set(autoCommands, forKey: "autoCommands") } }
    /// Show words above the pill while speaking (Apple on-device speech).
    @Published var liveText: Bool { didSet { d.set(liveText, forKey: "liveText2") } }
    /// Things the user taught Hey UC ("yaad rakho …"), one per line. Sent with every command.
    @Published var memory: String { didSet { d.set(memory, forKey: "memory") } }
    /// Lower the Mac's volume while listening.
    @Published var duckAudio: Bool { didSet { d.set(duckAudio, forKey: "duckAudio") } }
    @Published var contactNames: String { didSet { d.set(contactNames, forKey: "contactNames") } }
    @Published var naturalVoice: Bool { didSet { d.set(naturalVoice, forKey: "naturalVoice") } }
    @Published var voiceName: String { didSet { d.set(voiceName, forKey: "voiceName") } }
    @Published var speakAnswers: Bool { didSet { d.set(speakAnswers, forKey: "speakAnswers") } }
    @Published var confirmSend: Bool { didSet { d.set(confirmSend, forKey: "confirmSend") } }

    /// "Dheeraj = Rahul 2" lines → ["dheeraj": "Rahul 2"].
    var contactAliases: [String: String] {
        var out: [String: String] = [:]
        for line in contactNames.split(separator: "\n") {
            let parts = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            if parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty { out[parts[0].lowercased()] = parts[1] }
        }
        return out
    }

    @Published var screenAware: Bool { didSet { d.set(screenAware, forKey: "screenAware") } }
    @Published var echoCancel: Bool { didSet { d.set(echoCancel, forKey: "echoCancel2") } }

    var memoryFacts: [String] {
        memory.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    func remember(_ fact: String) {
        let f = fact.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !f.isEmpty, !memoryFacts.contains(f) else { return }
        memory = (memoryFacts + [f]).joined(separator: "\n")
    }

    /// Removes facts mentioning `keyword`. Returns how many were removed.
    func forget(_ keyword: String) -> Int {
        let k = keyword.lowercased().trimmingCharacters(in: .whitespaces)
        guard !k.isEmpty else { return 0 }
        let kept = memoryFacts.filter { !$0.lowercased().contains(k) }
        let removed = memoryFacts.count - kept.count
        memory = kept.joined(separator: "\n")
        return removed
    }

    /// Always listen for "Hey UC" (on-device) to take voice commands.
    @Published var wakeWord: Bool { didSet { d.set(wakeWord, forKey: "wakeWord") } }

    /// Usage stats.
    @Published var wordsToday: Int = 0
    @Published var wordsTotal: Int = 0

    /// Which Settings tab is showing (lets the app jump straight to Permissions or AI).
    @Published var settingsTab = "general"

    var onboarded: Bool {
        get { d.bool(forKey: "onboarded") }
        set { d.set(newValue, forKey: "onboarded") }
    }

    var snippetPairs: [(trigger: String, text: String)] {
        snippets.split(separator: "\n").compactMap { line in
            guard let eq = line.firstIndex(of: "=") else { return nil }
            let trigger = line[..<eq].trimmingCharacters(in: .whitespaces)
            let text = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            return trigger.isEmpty || text.isEmpty ? nil : (trigger, text)
        }
    }

    func countWords(_ text: String) {
        let n = text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).count
        let today = Self.dayKey()
        if d.string(forKey: "statsDay") != today { d.set(today, forKey: "statsDay"); wordsToday = 0 }
        wordsToday += n
        wordsTotal += n
        d.set(wordsToday, forKey: "wordsToday")
        d.set(wordsTotal, forKey: "wordsTotal")
    }

    /// Typing ~40 wpm vs speaking ~150 wpm.
    static func minutesSaved(_ words: Int) -> Int { Int((Double(words) / 40 - Double(words) / 150).rounded()) }

    private static func dayKey() -> String {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; return f.string(from: Date())
    }

    var dictionaryWords: [String] {
        dictionary.split(whereSeparator: { $0 == "\n" || $0 == "," })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    private init() {
        hotkey = HotkeyChoice(rawValue: d.string(forKey: "hotkey") ?? "") ?? .fn
        engine = EngineChoice(rawValue: d.string(forKey: "engine") ?? "") ?? .gemini
        language = d.string(forKey: "language") ?? "en-IN"
        whisperBaseURL = d.string(forKey: "whisperBaseURL") ?? "https://api.groq.com/openai/v1"
        whisperModel = d.string(forKey: "whisperModel") ?? "whisper-large-v3-turbo"
        whisperKey = Keychain.get("whisperKey")
        aiProvider = AIProvider(rawValue: d.string(forKey: "aiProvider") ?? "") ?? .gemini
        scriptStyle = ScriptStyle(rawValue: d.string(forKey: "scriptStyle") ?? "") ?? .roman
        let savedModel = d.string(forKey: "geminiModel")
        // gemini-flash-latest was the old default; it often took 30s+ or timed out.
        geminiModel = (savedModel == nil || savedModel == "gemini-flash-latest") ? "gemini-3.5-flash-lite" : savedModel!
        geminiKey = Keychain.get("geminiKey")
        azureSpeechKey = Keychain.get("azureSpeechKey")
        azureRegion = d.string(forKey: "azureRegion") ?? "centralindia"
        claudeModel = d.string(forKey: "claudeModel") ?? "claude-opus-5-5"
        anthropicKey = Keychain.get("anthropicKey")
        dictionary = d.string(forKey: "dictionary") ?? ""
        sounds = d.object(forKey: "sounds") as? Bool ?? true
        showBar = d.object(forKey: "showBar") as? Bool ?? true
        snippets = d.string(forKey: "snippets") ?? ""
        autoCommands = d.object(forKey: "autoCommands") as? Bool ?? true
        liveText = d.object(forKey: "liveText2") as? Bool ?? false
        wakeWord = d.object(forKey: "wakeWord") as? Bool ?? true
        memory = d.string(forKey: "memory") ?? ""
        duckAudio = d.object(forKey: "duckAudio") as? Bool ?? true
        screenAware = d.object(forKey: "screenAware") as? Bool ?? true
        contactNames = d.string(forKey: "contactNames") ?? ""
        naturalVoice = d.object(forKey: "naturalVoice") as? Bool ?? true
        voiceName = d.string(forKey: "voiceName") ?? "Charon"
        speakAnswers = d.object(forKey: "speakAnswers") as? Bool ?? true
        confirmSend = d.object(forKey: "confirmSend") as? Bool ?? true
        // Off by default: on macOS it also changes the mic sound for Fn dictation, which then mishears.
        echoCancel = d.object(forKey: "echoCancel2") as? Bool ?? false
        wordsTotal = d.integer(forKey: "wordsTotal")
        wordsToday = d.string(forKey: "statsDay") == Self.dayKey() ? d.integer(forKey: "wordsToday") : 0
    }
}
