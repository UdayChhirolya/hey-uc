import AppKit

/// Instant, offline handling of the simplest commands ("Chrome kholo", "volume kam karo", "pause"),
/// using what Apple's on-device recognizer heard. Anything not clearly one of these goes to Gemini.
enum FastCommands {
    private static let fillers: Set<String> = ["please", "do", "karo", "kar", "kardo", "karde", "de", "zara", "jaldi", "the", "app",
                                                "application", "ek", "kaam", "now", "abhi", "plz", "pls", "jara", "mera", "meri", "my", "to"]
    private static let openVerbs: Set<String> = ["open", "kholo", "khol", "kholna", "kolo", "kollo", "collo", "cholo", "launch",
                                                  "start", "chalu", "kholdo", "opened"]
    private static let closeVerbs: Set<String> = ["close", "quit", "band", "bandh", "exit"]
    private static let pauseWords: Set<String> = ["pause", "play", "resume", "rok", "roko", "ruko", "ruk", "stop"]
    private static let mediaWords: Set<String> = ["gaana", "gana", "song", "music", "video", "it", "this", "ye", "yeh"]
    private static let downWords: Set<String> = ["kam", "down", "low", "lower", "decrease", "kum", "dheere", "dhire", "less", "reduce", "come"]
    private static let upWords: Set<String> = ["zyada", "jyada", "ziada", "up", "badhao", "badha", "increase", "louder", "high", "tez", "more", "raise"]

    /// "okay bye", "ok bye", "okay by", "ओके बाय", "okbye".
    static func isOkayBye(_ words: [String]) -> Bool {
        let t = " " + words.joined(separator: " ") + " "
        let oks = ["okay", "ok", "okey", "okk", "o", "ओके", "ओक", "okay", "k"]
        let byes = ["bye", "by", "buy", "bai", "बाय", "बाई", "byebye"]
        for i in words.indices.dropLast() where oks.contains(words[i]) && byes.contains(words[i + 1]) { return true }
        return t.contains(" okbye ") || t.contains(" okaybye ")
    }

    static func isOkayBye(_ heard: String) -> Bool {
        isOkayBye(heard.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty })
    }

    static func match(_ heard: String) -> [VoiceStep]? {
        let words = heard.lowercased()
            .replacingOccurrences(of: "%", with: " percent")
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
        guard !words.isEmpty else { return nil }
        let set = Set(words)

        let text = " " + words.joined(separator: " ") + " "

        // Stay on / go away
        let stayOn = [" on rehna ", " on raho ", " on hi rehna ", " sunte raho ", " sunte rehna ", " stay on ", " keep listening ",
                      " active raho ", " active rehna ", " jab tak main na bolu ", " jab tak main na bolun ", " band mat hona ", " mat jana ",
                      " listening ", " listening mode ", " listen karo ", " listen mode ", " continue mode ", " continuous mode "]
        if stayOn.contains(where: text.contains) { return [VoiceStep(action: .stay_awake, target: "on", text: "")] }
        // Only "okay bye" ends stay-on mode (so a song or a stray "bas" can't switch it off).
        if Self.isOkayBye(words) { return [VoiceStep(action: .stay_awake, target: "off", text: "")] }

        guard words.count <= 7 else { return nil }

        // Scroll / move around ("thoda neeche", "aur upar scroll karo", "back jao", "right karo")
        let downs: Set<String> = ["neeche", "niche", "nichay", "nice", "down", "bottom"]
        let ups: Set<String> = ["upar", "uppar", "oopar", "ooper", "up", "top"]
        let navFillers: Set<String> = ["scroll", "thoda", "thodi", "aur", "or", "and", "jao", "karo", "kar", "do", "please", "zara", "sa", "se",
                                       "page", "more", "bit", "little", "a", "go", "ko", "bahut", "zyada", "jyada", "the", "screen", "ek", "baar"]
        let navRest = set.subtracting(navFillers)
        if set.contains("scroll") || (!navRest.isEmpty && navRest.isSubset(of: downs.union(ups))) {
            let dirWords = set.intersection(downs.union(ups))
            if dirWords.isEmpty && !set.contains("scroll") { return nil }
            if navRest.isSubset(of: downs.union(ups)) {
                let up = !set.intersection(ups).isEmpty
                let edge = set.contains("top") || set.contains("bottom")
                let amount = set.contains("thoda") || set.contains("thodi") || set.contains("little") || set.contains("bit") ? "little"
                    : (set.contains("bahut") || set.contains("zyada") || set.contains("jyada") || set.contains("page")) ? "more" : ""
                return [VoiceStep(action: .scroll, target: edge ? (up ? "top" : "bottom") : (up ? "up" : "down"), text: amount)]
            }
        }
        if !navRest.isEmpty, navRest.isSubset(of: ["back", "peeche", "piche", "wapas", "previous"]), set.contains("back") || set.contains("peeche") || set.contains("piche") {
            return [VoiceStep(action: .press_key, target: "back", text: "")]
        }
        if navRest == ["left"] { return [VoiceStep(action: .press_key, target: "left", text: "")] }
        if navRest == ["right"] { return [VoiceStep(action: .press_key, target: "right", text: "")] }

        // Lock the Mac ("Mac lock karo", "screen lock kar do", "lock my laptop")
        if set.contains("lock") || set.contains("lok") {
            let rest = set.subtracting(["lock", "lok", "mac", "macbook", "screen", "laptop", "computer", "system", "kar", "karo", "kardo", "do", "the", "my", "mera", "please"]).subtracting(fillers)
            if rest.isEmpty { return [VoiceStep(action: .press_key, target: "lock_screen", text: "")] }
        }

        // Volume
        if set.contains("volume") || set.contains("awaaz") || set.contains("awaz") || set.contains("sound") {
            let rest = set.subtracting(["volume", "awaaz", "awaz", "sound", "percent", "thoda", "thodi", "aur", "and", "set", "ko", "ki"]).subtracting(fillers)
            if let n = words.compactMap({ Int($0) }).first, rest.allSatisfy({ Int($0) != nil }) {
                return [VoiceStep(action: .set_volume, target: String(min(100, n)), text: "")]
            }
            if rest == ["mute"] { return [VoiceStep(action: .set_volume, target: "mute", text: "")] }
            if rest == ["full"] || rest == ["max"] { return [VoiceStep(action: .set_volume, target: "100", text: "")] }
            if !rest.isEmpty, rest.isSubset(of: downWords) { return [VoiceStep(action: .set_volume, target: "down", text: "")] }
            if !rest.isEmpty, rest.isSubset(of: upWords) { return [VoiceStep(action: .set_volume, target: "up", text: "")] }
            return nil
        }

        // Play / pause (no song name allowed: "play Kesariya" goes to Gemini)
        if !set.isDisjoint(with: pauseWords) {
            let rest = set.subtracting(pauseWords).subtracting(mediaWords).subtracting(fillers).subtracting(["the", "wapas", "again", "phir"])
            if rest.isEmpty { return [VoiceStep(action: .press_key, target: "play_pause", text: "")] }
        }

        // Open / close an app
        let isOpen = !set.isDisjoint(with: openVerbs)
        let isClose = !set.isDisjoint(with: closeVerbs)
        guard isOpen != isClose else { return nil }
        let nameWords = words.filter { !openVerbs.contains($0) && !closeVerbs.contains($0) && !fillers.contains($0) }
        guard !nameWords.isEmpty, nameWords.count <= 3, let app = MacActions.exactApp(nameWords.joined(separator: " ")) else { return nil }
        return [VoiceStep(action: isOpen ? .open_app : .quit_app, target: app, text: "")]
    }
}

extension MacActions {
    private static let aliases = ["chrome": "google chrome", "vs code": "visual studio code", "vscode": "visual studio code",
                                  "code": "visual studio code", "settings": "system settings", "whats app": "whatsapp",
                                  "what's app": "whatsapp", "you tube": "youtube", "terminal": "terminal", "notes": "notes"]

    /// An installed app whose name is exactly what was said (after common aliases). No guessing.
    static func exactApp(_ spoken: String) -> String? {
        let wanted = aliases[spoken] ?? spoken
        let dirs = ["/Applications", "/System/Applications", "/System/Applications/Utilities", "/Applications/Utilities",
                    NSHomeDirectory() + "/Applications"]
        for dir in dirs {
            let items = (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []
            if let hit = items.first(where: { $0.hasSuffix(".app") && $0.dropLast(4).lowercased() == wanted }) {
                return String(hit.dropLast(4))
            }
        }
        return nil
    }
}
