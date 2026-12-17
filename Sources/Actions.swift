import AppKit
import ApplicationServices
import Contacts
import EventKit
import SwiftUI

/// The things Hey UC can do on your Mac when you give it a voice command.
enum MacActions {
    /// Opens an app by (approximate) name. Returns the name that was opened.
    static func openApp(_ name: String) -> String? {
        let wanted = name.lowercased()
            .replacingOccurrences(of: ".app", with: "")
            .trimmingCharacters(in: .whitespaces)
        let aliases = ["chrome": "google chrome", "vs code": "visual studio code", "vscode": "visual studio code",
                       "settings": "system settings", "mail": "mail", "whatsapp": "whatsapp", "code": "visual studio code"]
        let target = aliases[wanted] ?? wanted

        let dirs = ["/Applications", "/System/Applications", "/System/Applications/Utilities",
                    "/Applications/Utilities", NSHomeDirectory() + "/Applications", "/System/Library/CoreServices"]
        var apps: [URL] = []
        for dir in dirs {
            let items = (try? FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: dir), includingPropertiesForKeys: nil)) ?? []
            apps += items.filter { $0.pathExtension == "app" }
        }
        func appName(_ u: URL) -> String { u.deletingPathExtension().lastPathComponent.lowercased() }

        let match = apps.first { appName($0) == target }
            ?? apps.first { appName($0).hasPrefix(target) }
            ?? apps.first { appName($0).contains(target) }
            ?? apps.first { target.contains(appName($0)) && appName($0).count > 3 }
        guard let url = match else { return nil }
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
        return url.deletingPathExtension().lastPathComponent
    }

    static let browserNames = ["google chrome", "safari", "arc", "firefox", "microsoft edge", "brave browser", "opera", "chromium"]

    static func appURL(named name: String) -> URL? {
        NSWorkspace.shared.runningApplications.first { $0.cleanName?.lowercased() == name.lowercased() }?.bundleURL
    }

    /// Opens a web address, in `browser` if given (e.g. the Chrome window the user just asked for).
    @discardableResult
    static func openURL(_ string: String, browser: String? = nil) -> Bool {
        var s = fixGmail(string.trimmingCharacters(in: .whitespaces))
        // A Google link for a specific account opens in the Chrome profile signed in with it.
        if let r = s.range(of: #"authuser=([^&]+)"#, options: .regularExpression) {
            let email = String(s[r].dropFirst("authuser=".count)).removingPercentEncoding ?? ""
            if email.contains("@"), ChromeProfiles.open(s, email: email) { return true }
        }
        if !s.contains("://") { s = "https://" + s }
        guard let url = URL(string: s), url.scheme == "https" || url.scheme == "http" else { return false }
        if let browser, let app = appURL(named: browser) {
            NSWorkspace.shared.open([url], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
            return true
        }
        return NSWorkspace.shared.open(url)
    }

    /// "mail.google.com/mail/u/someone@gmail.com" (a common model mistake) → the working "?authuser=" form.
    static func fixGmail(_ s: String) -> String {
        guard s.contains("mail.google.com"), !s.contains("view=cm"), !s.contains("authuser="),
              let r = s.range(of: #"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}"#, options: .regularExpression) else { return s }
        let email = s[r]
        return "https://mail.google.com/mail/u/?authuser=\(email)"
    }

    @discardableResult
    static func webSearch(_ query: String, site: String, browser: String? = nil) -> Bool {
        let base: String
        let key: String
        switch site.lowercased() {
        case let s where s.contains("youtube"): base = "https://www.youtube.com/results"; key = "search_query"
        case let s where s.contains("amazon"): base = "https://www.amazon.in/s"; key = "k"
        case let s where s.contains("flipkart"): base = "https://www.flipkart.com/search"; key = "q"
        case let s where s.contains("wiki"): base = "https://en.wikipedia.org/w/index.php"; key = "search"
        case let s where s.contains("github"): base = "https://github.com/search"; key = "q"
        case let s where s.contains("map"): base = "https://www.google.com/maps/search/"; key = "api"
        default: base = "https://www.google.com/search"; key = "q"
        }
        var c = URLComponents(string: base)!
        if key == "api" {
            c.path += query
        } else {
            c.queryItems = [URLQueryItem(name: key, value: query)]
        }
        guard let url = c.url else { return false }
        return openURL(url.absoluteString, browser: browser)
    }

    static func quitApp(_ name: String) -> String? {
        let wanted = name.lowercased()
        let app = NSWorkspace.shared.runningApplications.first {
            guard let n = $0.cleanName?.lowercased(), $0.activationPolicy == .regular else { return false }
            return n == wanted || n.contains(wanted) || wanted.contains(n)
        }
        guard let app, app.bundleIdentifier != Bundle.main.bundleIdentifier else { return nil }
        app.terminate()
        return app.cleanName
    }

    /// Waits until the app is in front (so the next step lands in it).
    static func waitUntilFrontmost(_ name: String, timeout: TimeInterval = 4) async {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if NSWorkspace.shared.frontmostApplication?.cleanName?.lowercased() == name.lowercased() { break }
            try? await Task.sleep(for: .milliseconds(100))
        }
        try? await Task.sleep(for: .milliseconds(250)) // let its window settle
    }

    // MARK: Keyboard

    /// Locks the Mac right away (same as  → Lock Screen). Falls back to Control + Command + Q.
    static func lockScreen() -> Bool {
        guard let h = dlopen("/System/Library/PrivateFrameworks/login.framework/Versions/Current/login", RTLD_NOW),
              let sym = dlsym(h, "SACLockScreenImmediate") else { return false }
        typealias Fn = @convention(c) () -> Int32
        _ = unsafeBitCast(sym, to: Fn.self)()
        Log.write("Locked the screen")
        return true
    }

    static func pressKey(_ name: String) -> Bool {
        let cmd = CGEventFlags.maskCommand
        let map: [String: (CGKeyCode, CGEventFlags)] = [
            "return": (36, []), "enter": (36, []), "down": (125, []), "up": (126, []), "left": (123, []), "right": (124, []), "tab": (48, []), "escape": (53, []), "space": (49, []),
            "new_tab": (17, cmd), "close_tab": (13, cmd), "new_window": (45, cmd), "reload": (15, cmd),
            "back": (33, cmd), "forward": (30, cmd), "select_all": (0, cmd), "copy": (8, cmd), "paste": (9, cmd),
            "undo": (6, cmd), "save": (1, cmd), "find": (3, cmd), "scroll_down": (121, []), "scroll_up": (116, []), "home": (115, []), "end": (119, []), "focus_address": (37, cmd), "lock_screen": (12, [cmd, .maskControl]),
        ]
        if name == "play_pause" { return mediaKey(16) } // NX_KEYTYPE_PLAY
        if name == "lock_screen", lockScreen() { return true }
        guard let (code, flags) = map[name] else { return false }
        let src = CGEventSource(stateID: .combinedSessionState)
        let down = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: true)
        let up = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: false)
        down?.flags = flags
        up?.flags = flags
        down?.post(tap: .cghidEventTap)
        up?.post(tap: .cghidEventTap)
        return true
    }

    private static func mediaKey(_ key: Int32) -> Bool {
        for down in [true, false] {
            let flags = NSEvent.ModifierFlags(rawValue: down ? 0xa00 : 0xb00)
            let data1 = Int((key << 16) | ((down ? 0xa : 0xb) << 8))
            let event = NSEvent.otherEvent(with: .systemDefined, location: .zero, modifierFlags: flags, timestamp: 0,
                                           windowNumber: 0, context: nil, subtype: 8, data1: data1, data2: -1)
            event?.cgEvent?.post(tap: .cghidEventTap)
        }
        return true
    }

    // MARK: Volume

    static func setVolume(_ value: String) -> String {
        let script: String
        let v = value.lowercased()
        if v == "mute" {
            script = "set volume with output muted"
        } else if v == "up" || v == "down" {
            script = "set volume without output muted\nset volume output volume ((output volume of (get volume settings)) \(v == "up" ? "+" : "-") 15)"
        } else if let n = Int(v.filter(\.isNumber)) {
            script = "set volume without output muted\nset volume output volume \(min(100, max(0, n)))"
        } else {
            return "Volume?"
        }
        var err: NSDictionary?
        NSAppleScript(source: script)?.executeAndReturnError(&err)
        if let err { Log.write("Volume script failed: \(err)") }
        let now = NSAppleScript(source: "output volume of (get volume settings)")?.executeAndReturnError(nil).int32Value ?? 0
        return v == "mute" ? "Muted" : "Volume \(now)%"
    }

    // MARK: Reminders

    private static let store = EKEventStore()

    /// Adds a reminder to Apple Reminders. `due` is "yyyy-MM-dd'T'HH:mm" local time, or empty.
    static func addReminder(title: String, due: String) async throws -> String {
        let granted = try await store.requestFullAccessToReminders()
        guard granted else {
            throw BoloError.message("Allow Reminders for Hey UC in System Settings → Privacy & Security → Reminders.")
        }
        let reminder = EKReminder(eventStore: store)
        reminder.title = title
        reminder.calendar = store.defaultCalendarForNewReminders()
        var when = ""
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd'T'HH:mm"
        if let date = f.date(from: due) {
            reminder.dueDateComponents = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: date)
            reminder.addAlarm(EKAlarm(absoluteDate: date))
            let out = DateFormatter()
            out.dateFormat = "d MMM, h:mm a"
            when = " · " + out.string(from: date)
        }
        try store.save(reminder, commit: true)
        return when
    }
}

// MARK: - Answer window

/// A small floating card that shows Hey UC's answer to a question, with a Copy button.
final class AnswerPanel {
    static let shared = AnswerPanel()
    private var panel: NSPanel?

    func show(title: String, text: String) {
        panel?.close()
        let view = AnswerView(title: title, text: text,
                              copy: { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string) },
                              close: { [weak self] in self?.panel?.close() })
        let hosting = NSHostingView(rootView: view)
        let size = hosting.fittingSize
        let p = NSPanel(contentRect: NSRect(origin: .zero, size: NSSize(width: 420, height: min(max(size.height, 120), 520))),
                        styleMask: [.titled, .closable, .nonactivatingPanel, .utilityWindow, .resizable],
                        backing: .buffered, defer: false)
        p.title = "Hey UC"
        p.level = .floating
        p.isReleasedWhenClosed = false
        p.contentView = hosting
        if let screen = NSScreen.main?.visibleFrame {
            p.setFrameOrigin(NSPoint(x: screen.midX - 210, y: screen.minY + 90))
        }
        p.orderFrontRegardless()
        panel = p
    }
}

private struct AnswerView: View {
    let title: String
    let text: String
    let copy: () -> Void
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            ScrollView {
                Text(text).font(.system(size: 13)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                Spacer()
                Button("Copy") { copy(); close() }
                Button("Close") { close() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(14)
        .frame(width: 420)
        .frame(minHeight: 120, maxHeight: 520)
    }
}

// MARK: - Messaging (WhatsApp / iMessage)


enum Messenger {
    struct Person { let name: String; let phone: String }

    /// Common ways people say family members, so "mummy" also finds a contact saved as "Mom" or "Maa".
    private static let relations: [[String]] = [
        ["mummy", "mumma", "mom", "mommy", "maa", "ma", "mother", "mumy", "amma", "mataji"],
        ["papa", "dad", "daddy", "father", "pappa", "pitaji", "abbu"],
        ["bhai", "bhaiya", "brother", "bro"],
        ["didi", "sister", "behen", "sis"],
        ["wife", "biwi", "patni"], ["husband", "pati"],
        ["dadi", "grandma", "granny"], ["dada", "grandpa"], ["nani"], ["nana"],
    ]

    /// Finds a contact by how the user said it ("Mummy", "Rahul", "Rahul Sharma").
    static func findContact(_ spoken: String) async throws -> Person? {
        let store = CNContactStore()
        guard try await store.requestAccess(for: .contacts) else {
            throw BoloError.message("Allow Contacts for Hey UC in System Settings → Privacy & Security → Contacts.")
        }
        let query = spoken.lowercased()
            .replacingOccurrences(of: " ji", with: "")
            .replacingOccurrences(of: "meri ", with: "").replacingOccurrences(of: "mere ", with: "")
            .trimmingCharacters(in: .whitespaces)
        let synonyms = relations.first { $0.contains(query) } ?? [query]

        let keys = [CNContactGivenNameKey, CNContactFamilyNameKey, CNContactNicknameKey, CNContactOrganizationNameKey,
                    CNContactPhoneNumbersKey] as [CNKeyDescriptor]
        var best: (score: Int, contact: CNContact)?
        try store.enumerateContacts(with: CNContactFetchRequest(keysToFetch: keys)) { c, _ in
            guard !c.phoneNumbers.isEmpty else { return }
            let full = "\(c.givenName) \(c.familyName)".lowercased().trimmingCharacters(in: .whitespaces)
            let names = [full, c.givenName.lowercased(), c.nickname.lowercased(), c.organizationName.lowercased()].filter { !$0.isEmpty }
            var score = 0
            for s in synonyms {
                for n in names {
                    let bare = n.split(separator: " ").filter { !$0.allSatisfy(\.isNumber) }.joined(separator: " ")
                    if bare == s { score = max(score, 95) }
                    else if soundsAlike(bare, s) { score = max(score, 85) }
                    else if let w = bare.split(separator: " ").first, soundsAlike(String(w), s) { score = max(score, 55) }
                    if n == s { score = max(score, 100) }
                    else if n.split(separator: " ").contains(Substring(s)) { score = max(score, 80) }
                    else if s.count >= 3 && n.hasPrefix(s) { score = max(score, 60) }
                    else if s.count >= 4 && n.contains(s) { score = max(score, 40) }
                }
            }
            if score > (best?.score ?? 0) { best = (score, c) }
        }
        guard let c = best?.contact else { return nil }
        let mobile = c.phoneNumbers.first { ($0.label ?? "").lowercased().contains("mobile") || ($0.label ?? "").contains("iPhone") } ?? c.phoneNumbers[0]
        let name = [c.givenName, c.familyName].filter { !$0.isEmpty }.joined(separator: " ")
        return Person(name: name.isEmpty ? c.nickname : name, phone: internationalDigits(mobile.value.stringValue))
    }

    /// Indian names are spelled many ways: Dheeraj / Dhiraj / Diraj, Mohit / Mohith, Pooja / Puja, Vishal / Wishal.
    static func phoneticKey(_ s: String) -> String {
        var t = ScreenReader.normalize(s)
        for (a, b) in [("ee", "i"), ("ii", "i"), ("oo", "u"), ("uu", "u"), ("aa", "a"), ("w", "v"), ("z", "j"), ("q", "k"),
                       ("ck", "k"), ("ph", "f"), ("y", "i"), ("h", ""), ("e", "i")] {
            t = t.replacingOccurrences(of: a, with: b)
        }
        var out = ""
        for ch in t where ch != " " { if out.last != ch { out.append(ch) } } // "dhirraj" → "diraj"
        return out
    }

    static func soundsAlike(_ a: String, _ b: String) -> Bool {
        let x = phoneticKey(a), y = phoneticKey(b)
        return x.count >= 3 && x == y
    }

    /// Calls someone. WhatsApp (voice or video) by default; "phone" calls through the iPhone (FaceTime / Continuity).
    static func call(_ spokenName: String, how: String) async throws -> String {
        let spoken = resolve(spokenName)
        let h = how.lowercased()
        if h.contains("phone") || h.contains("facetime") || h.contains("mobile") {
            let digits = spoken.filter(\.isNumber)
            let person = digits.count >= 10 ? Person(name: spoken, phone: internationalDigits(spoken)) : try await findContact(spoken)
            guard let person else { throw BoloError.message("“\(spoken)” isn't in your Mac's Contacts.") }
            let scheme = h.contains("facetime") ? "facetime" : "tel"
            guard let url = URL(string: "\(scheme)://+\(person.phone)"), NSWorkspace.shared.open(url) else {
                throw BoloError.message("Couldn't start the call.")
            }
            return person.name
        }
        let video = h.contains("video")
        let who = try await whatsApp(to: spoken, text: "", send: false)
        try? await Task.sleep(for: .milliseconds(900))
        guard pressCallButton(video: video) else {
            dumpChatHeader()
            throw BoloError.message("Opened \(who)'s chat, but couldn't find WhatsApp's call button.")
        }
        // Newer WhatsApp shows a small menu (Voice / Video) after the call button.
        try? await Task.sleep(for: .milliseconds(600))
        _ = pressCallMenuItem(video: video)
        Log.write("WhatsApp: started a \(video ? "video" : "voice") call")
        return who
    }

    private static func callTexts(_ item: ScreenReader.Item) -> String {
        item.texts.joined(separator: " ").lowercased()
    }

    /// The call buttons sit at the top of the open chat (right side of the window).
    private static func pressCallButton(video: Bool) -> Bool {
        guard let (window, wf) = ScreenReader.window(of: "WhatsApp") else { return false }
        let candidates = ScreenReader.items(in: window, limit: 20000).filter {
            $0.frame.width > 4 && $0.frame.midX > wf.minX + wf.width * 0.35 && $0.frame.minY < wf.minY + 160
                && ($0.role == "AXButton" || $0.role == "AXMenuButton" || $0.role == "AXPopUpButton")
        }
        let pick = video
            ? candidates.first { callTexts($0).contains("video") }
            : candidates.first { let t = callTexts($0); return (t.contains("voice") || t.contains("audio")) && !t.contains("video") }
              ?? candidates.first { let t = callTexts($0); return t.contains("call") && !t.contains("video") }
              ?? candidates.first { callTexts($0).contains("call") }
        guard let pick else { return false }
        if AXUIElementPerformAction(pick.element, kAXPressAction as CFString) != .success { ScreenReader.click(pick.frame) }
        return true
    }

    private static func pressCallMenuItem(video: Bool) -> Bool {
        guard let (window, _) = ScreenReader.window(of: "WhatsApp") else { return false }
        let items = ScreenReader.items(in: window, limit: 20000).filter { ["AXMenuItem", "AXButton"].contains($0.role) }
        let want = video ? ["video call"] : ["voice call", "audio call"]
        guard let hit = items.first(where: { i in want.contains { callTexts(i).contains($0) } }) else { return false }
        if AXUIElementPerformAction(hit.element, kAXPressAction as CFString) != .success { ScreenReader.click(hit.frame) }
        return true
    }

    /// If the call button can't be found, note what the top of the chat looks like (to fix the matching).
    private static func dumpChatHeader() {
        guard let (window, wf) = ScreenReader.window(of: "WhatsApp") else { return }
        let lines = ScreenReader.items(in: window, limit: 20000)
            .filter { $0.frame.minY < wf.minY + 200 && $0.frame.midX > wf.minX + wf.width * 0.35 }
            .map { "\($0.role) \(Int($0.frame.minX)),\(Int($0.frame.minY)) \($0.texts.joined(separator: " | ").prefix(60))" }
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/HeyUC-whatsapp-call.txt")
        try? lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
        Log.write("WhatsApp: call button not found, details in HeyUC-whatsapp-call.txt")
    }

    /// "+91 98765-43210" / "098765 43210" / "9876543210" → "919876543210".
    static func internationalDigits(_ raw: String) -> String {
        var digits = raw.filter(\.isNumber)
        if raw.trimmingCharacters(in: .whitespaces).hasPrefix("+") { return digits }
        if digits.hasPrefix("00") { return String(digits.dropFirst(2)) }
        if digits.hasPrefix("0") { digits.removeFirst() }
        if digits.count == 10 { return "91" + digits } // Indian mobile without country code
        return digits
    }

    /// Opens the person's chat in WhatsApp and puts the message in the box. Returns the chat's name.
    /// Order: WhatsApp's own recent-chat list (exact name first) → WhatsApp search → Mac Contacts.
    /// How the last chat was found, e.g. "chat list: “Maa ❤️”" (fed back to Gemini so corrections can be learned).
    static var lastResolution = ""

    /// "How you say it" → "how it's saved" (Settings → People).
    static var aliases: [String: String] = [:]
    /// Asked right before a message is sent; return false to keep it as a draft. Shows a cancellable countdown.
    static var beforeSend: ((String) async -> Bool)?

    static func resolve(_ spoken: String) -> String {
        let key = spoken.lowercased().trimmingCharacters(in: .whitespaces)
        if let hit = aliases[key] { return hit }
        let n = ScreenReader.normalize(spoken)
        return aliases.first { ScreenReader.normalize($0.key) == n || soundsAlike($0.key, spoken) }?.value ?? spoken
    }

    private static func confirmedSend(_ who: String) async -> Bool {
        guard let beforeSend else { return true }
        return await beforeSend(who)
    }

    static func whatsApp(to spokenName: String, text: String, send: Bool) async throws -> String {
        let spoken = resolve(spokenName)
        // A phone number (taught via memory) opens that exact chat.
        let digits = spoken.filter(\.isNumber)
        if digits.count >= 10, digits.count >= spoken.filter({ !$0.isWhitespace }).count - 2 {
            let phone = internationalDigits(spoken)
            try openWhatsAppURL(phone: phone, text: text)
            lastResolution = "phone number \(phone)"
            await MacActions.waitUntilFrontmost("WhatsApp")
            try? await Task.sleep(for: .milliseconds(1200))
            if send && !text.isEmpty, await confirmedSend(spoken) { _ = MacActions.pressKey("return") }
            return spoken
        }

        guard let opened = MacActions.openApp("WhatsApp") else { throw BoloError.message("WhatsApp is not installed.") }
        await MacActions.waitUntilFrontmost(opened)

        var chat = findChat(spoken, strict: true)
        if chat == nil {
            // Not in the visible recent chats: type the name into WhatsApp's search box.
            if searchWhatsApp(spoken) {
                try? await Task.sleep(for: .milliseconds(1300))
                chat = findChat(spoken, strict: false)
            }
            // Spelled differently in WhatsApp ("Dheeraj" vs "Dhiraj"): search the first letters and compare by sound.
            if chat == nil, spoken.count > 3, searchWhatsApp(String(spoken.prefix(2))) {
                try? await Task.sleep(for: .milliseconds(1300))
                chat = findChat(spoken, strict: false).flatMap { $0.score >= 65 ? $0 : nil }
            }
        }

        if let chat {
            ScreenReader.click(chat.frame)
            lastResolution = "WhatsApp chat list: “\(chat.name)”"
            Log.write("WhatsApp: opened chat from the chat list (match \(chat.score))")
            try? await Task.sleep(for: .milliseconds(800))
            if !text.isEmpty {
                focusComposeBox()
                try? await Task.sleep(for: .milliseconds(250))
                Paster.paste(text)
                try? await Task.sleep(for: .milliseconds(450))
                if send, await confirmedSend(chat.name) { _ = MacActions.pressKey("return") }
            }
            return chat.name
        }

        // Last resort: the number from Mac Contacts.
        dumpChatList()
        _ = MacActions.pressKey("escape")
        if let person = try await findContact(spoken) {
            try openWhatsAppURL(phone: person.phone, text: text)
            lastResolution = "Mac Contacts: “\(person.name)” (WhatsApp chat list could not be read)"
            Log.write("WhatsApp: chat not in the list, opened via Contacts")
            try? await Task.sleep(for: .milliseconds(1500))
            if send && !text.isEmpty, await confirmedSend(person.name) { _ = MacActions.pressKey("return") }
            return person.name
        }
        throw BoloError.message("Couldn't find a chat called “\(spoken)” in WhatsApp.")
    }

    private static func openWhatsAppURL(phone: String, text: String) throws {
        var c = URLComponents()
        c.scheme = "whatsapp"
        c.host = "send"
        c.queryItems = [URLQueryItem(name: "phone", value: phone)]
        if !text.isEmpty { c.queryItems?.append(URLQueryItem(name: "text", value: text)) }
        guard let url = c.url, NSWorkspace.shared.open(url) else { throw BoloError.message("Couldn't open WhatsApp.") }
    }

    /// When the chat list can't be read, note how WhatsApp's screen looks (left side only) to fix the matching.
    private static func dumpChatList() {
        guard let (window, wf) = ScreenReader.window(of: "WhatsApp") else {
            Log.write("WhatsApp: no window readable via Accessibility"); return
        }
        let all = ScreenReader.items(in: window, limit: 20000)
        var lines = ["window \(wf), \(all.count) elements"]
        for item in all where item.frame.midX < wf.minX + wf.width * 0.45 || item.frame == .zero {
            let t = item.texts.map { String($0.prefix(40)) }.joined(separator: " | ")
            lines.append("\(item.role) \(Int(item.frame.minX)),\(Int(item.frame.minY)) \(Int(item.frame.width))x\(Int(item.frame.height)) \(t)")
            if lines.count > 400 { break }
        }
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/HeyUC-whatsapp.txt")
        try? lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
        Log.write("WhatsApp: chat list not readable (\(all.count) elements), details in HeyUC-whatsapp.txt")
    }

    private struct ChatMatch { let name: String; let frame: CGRect; let score: Int }

    /// Looks through the chat list (left side of the window). Exact name beats "Badi Mummy";
    /// among equals, the one higher up (more recent) wins.
    private static func findChat(_ spoken: String, strict: Bool) -> ChatMatch? {
        guard let (window, wf) = ScreenReader.window(of: "WhatsApp") else { return nil }
        let q = ScreenReader.normalize(spoken.replacingOccurrences(of: " ji", with: ""))
        let synonyms = relations.first { $0.contains(q) } ?? [q]
        var best: ChatMatch?
        for item in ScreenReader.items(in: window, limit: 20000) {
            let f = item.frame
            guard f.width > 20, f.height > 10, f.midX < wf.minX + wf.width * 0.45, f.minY > wf.minY + 40,
                  item.role != "AXTextField", item.role != "AXSearchField", item.role != "AXTextArea" else { continue }
            for raw in item.texts {
                // Cells often read "Mummy, 10:32 AM, last message…": the first part is the chat name.
                let first = raw.split(separator: ",").first.map(String.init) ?? raw
                for candidate in [raw, first] {
                    let n = ScreenReader.normalize(candidate)
                    guard !n.isEmpty, n.count < 60 else { continue }
                    var score = 0
                    let bare = n.split(separator: " ").filter { !$0.allSatisfy(\.isNumber) }.joined(separator: " ")
                    if n == q { score = 100 }
                    else if synonyms.contains(n) { score = 90 }
                    else if bare == q { score = 95 } // "Rahul 2" for "Dheeraj"
                    else if Messenger.soundsAlike(bare, q) { score = 88 } // "Dheeraj" for "Dhiraj"
                    else if let firstWord = bare.split(separator: " ").first, Messenger.soundsAlike(String(firstWord), q),
                            bare.split(separator: " ").count <= 2 { score = 65 } // "Dheeraj Office" for "Dhiraj"
                    else if n.hasPrefix(q + " ") && n.split(separator: " ").count <= 2 { score = 70 } // "mummy ji"
                    else if n.split(separator: " ").contains(Substring(q)) { score = 40 } // "badi mummy"
                    else if synonyms.contains(where: { n.split(separator: " ").contains(Substring($0)) }) { score = 30 }
                    guard score > 0 else { continue }
                    if score > (best?.score ?? 0) || (score == best?.score && f.minY < (best?.frame.minY ?? .infinity)) {
                        best = ChatMatch(name: candidate.trimmingCharacters(in: .whitespaces), frame: f, score: score)
                    }
                }
            }
        }
        guard let best, best.score >= (strict ? 85 : 30) else { return nil }
        return best
    }

    /// Clicks WhatsApp's search box (top of the chat list) and types the name.
    private static func searchWhatsApp(_ name: String) -> Bool {
        guard let (window, wf) = ScreenReader.window(of: "WhatsApp") else { return false }
        let fields = ScreenReader.items(in: window).filter {
            ($0.role == "AXTextField" || $0.role == "AXSearchField") && $0.frame.midX < wf.minX + wf.width * 0.45
        }
        if let field = fields.min(by: { $0.frame.minY < $1.frame.minY }) {
            ScreenReader.click(field.frame)
        } else {
            _ = MacActions.pressKey("find")
        }
        usleep(250_000)
        _ = MacActions.pressKey("select_all")
        Paster.paste(name)
        return true
    }

    /// Clicks the message box at the bottom of the open chat.
    private static func focusComposeBox() {
        guard let (window, wf) = ScreenReader.window(of: "WhatsApp") else { return }
        let boxes = ScreenReader.items(in: window).filter {
            ($0.role == "AXTextArea" || $0.role == "AXTextField") && $0.frame.midX > wf.minX + wf.width * 0.4
        }
        if let box = boxes.max(by: { $0.frame.minY < $1.frame.minY }) { ScreenReader.click(box.frame) }
    }

    /// iMessage / SMS through the Messages app.
    static func iMessage(to spokenName: String, text: String, send: Bool) async throws -> String {
        let spoken = resolve(spokenName)
        guard let person = try await findContact(spoken) else {
            throw BoloError.message("“\(spoken)” isn't in your Contacts.")
        }
        var c = URLComponents()
        c.scheme = "sms"
        c.path = "+" + person.phone
        if !text.isEmpty { c.queryItems = [URLQueryItem(name: "body", value: text)] }
        guard let url = c.url, NSWorkspace.shared.open(url) else { throw BoloError.message("Couldn't open Messages.") }
        await MacActions.waitUntilFrontmost("Messages")
        try? await Task.sleep(for: .milliseconds(700))
        if send && !text.isEmpty, await confirmedSend(spoken) { _ = MacActions.pressKey("return") }
        return person.name
    }
}

// MARK: - YouTube

extension MacActions {
    /// Finds the first video for a search and opens it, so it starts playing (not just the results page).
    static func youtubePlay(_ query: String, browser: String?) async -> Bool {
        var c = URLComponents(string: "https://www.youtube.com/results")!
        c.queryItems = [URLQueryItem(name: "search_query", value: query)]
        guard let searchURL = c.url else { return false }
        var req = URLRequest(url: searchURL)
        req.timeoutInterval = 6
        req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 14_0) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126 Safari/537.36",
                     forHTTPHeaderField: "User-Agent")
        req.setValue("en-IN,en;q=0.9", forHTTPHeaderField: "Accept-Language")
        if let (data, _) = try? await URLSession.shared.data(for: req),
           let html = String(data: data, encoding: .utf8),
           let range = html.range(of: #""videoId":"[A-Za-z0-9_-]{11}""#, options: .regularExpression) {
            let id = html[range].dropFirst(11).dropLast(1)
            return openYouTube("https://www.youtube.com/watch?v=\(id)", browser: browser)
        }
        // Couldn't read the results: fall back to the results page.
        return openYouTube(searchURL.absoluteString, browser: browser)
    }

    /// If YouTube is already open in the browser in front, play in THAT tab (so two songs never play at once).
    private static func openYouTube(_ url: String, browser: String?) -> Bool {
        let front = NSWorkspace.shared.frontmostApplication?.cleanName?.lowercased() ?? ""
        if browserNames.contains(front), let current = ScreenContext.frontBrowserURL(), current.contains("youtube.com") {
            _ = pressKey("focus_address")
            usleep(150_000)
            Paster.paste(url)
            usleep(250_000)
            _ = pressKey("return")
            Log.write("Played in the same YouTube tab")
            return true
        }
        return openURL(url, browser: browser)
    }

    /// Play / pause: YouTube's own "k" shortcut when a browser is in front, otherwise the media key.
    static func playPause() {
        let front = NSWorkspace.shared.frontmostApplication?.cleanName?.lowercased() ?? ""
        if browserNames.contains(front) {
            let src = CGEventSource(stateID: .combinedSessionState)
            for down in [true, false] { CGEvent(keyboardEventSource: src, virtualKey: 40, keyDown: down)?.post(tap: .cghidEventTap) } // "k"
        } else {
            _ = pressKey("play_pause")
        }
    }
}

// MARK: - Reading other apps' screens (Accessibility)

/// Finds things on screen in another app (e.g. a chat in WhatsApp's chat list) and clicks them.
enum ScreenReader {
    struct Item { let element: AXUIElement; let role: String; let texts: [String]; let frame: CGRect }

    static func window(of appName: String) -> (AXUIElement, CGRect)? {
        guard let app = NSWorkspace.shared.runningApplications.first(where: { $0.activationPolicy == .regular && $0.cleanName?.lowercased() == appName.lowercased() }) else { return nil }
        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(axApp, 1.0)
        var ref: CFTypeRef?
        if AXUIElementCopyAttributeValue(axApp, kAXFocusedWindowAttribute as CFString, &ref) != .success {
            guard AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &ref) == .success,
                  let first = (ref as? [AXUIElement])?.first else { return nil }
            return (first, frame(first))
        }
        let win = ref as! AXUIElement
        return (win, frame(win))
    }

    static func items(in root: AXUIElement, limit: Int = 5000) -> [Item] {
        var out: [Item] = []
        var queue: [AXUIElement] = [root]
        var seen = 0
        while !queue.isEmpty, seen < limit {
            let e = queue.removeFirst()
            seen += 1
            let role = string(e, kAXRoleAttribute) ?? ""
            let texts = [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute, "AXLabel"]
                .compactMap { string(e, $0) }.filter { !$0.isEmpty }
            out.append(Item(element: e, role: role, texts: texts, frame: frame(e)))
            var kids: CFTypeRef?
            if AXUIElementCopyAttributeValue(e, kAXChildrenAttribute as CFString, &kids) == .success, let arr = kids as? [AXUIElement] {
                queue.append(contentsOf: arr)
            }
        }
        return out
    }

    static func click(_ rect: CGRect) {
        let p = CGPoint(x: rect.midX, y: rect.midY)
        let src = CGEventSource(stateID: .combinedSessionState)
        CGEvent(mouseEventSource: src, mouseType: .leftMouseDown, mouseCursorPosition: p, mouseButton: .left)?.post(tap: .cghidEventTap)
        CGEvent(mouseEventSource: src, mouseType: .leftMouseUp, mouseCursorPosition: p, mouseButton: .left)?.post(tap: .cghidEventTap)
    }

    /// Lowercase letters/digits only: "Mummy ❤️" → "mummy".
    static func normalize(_ s: String) -> String {
        let kept = s.lowercased().unicodeScalars.map { CharacterSet.alphanumerics.contains($0) ? Character($0) : " " }
        return String(kept).split(separator: " ").joined(separator: " ")
    }

    private static func frame(_ e: AXUIElement) -> CGRect {
        var pos = CGPoint.zero, size = CGSize.zero
        var v: CFTypeRef?
        if AXUIElementCopyAttributeValue(e, kAXPositionAttribute as CFString, &v) == .success, let v { AXValueGetValue(v as! AXValue, .cgPoint, &pos) }
        if AXUIElementCopyAttributeValue(e, kAXSizeAttribute as CFString, &v) == .success, let v { AXValueGetValue(v as! AXValue, .cgSize, &size) }
        return CGRect(origin: pos, size: size)
    }

    private static func string(_ e: AXUIElement, _ attr: String) -> String? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(e, attr as CFString, &v) == .success else { return nil }
        return v as? String
    }
}

// MARK: - Lower music while you talk

/// Turns the Mac's volume down while Hey UC is listening, so a song playing on the speakers
/// doesn't drown out your voice (or keep the recording going forever), then puts it back.
enum Ducker {
    private static let queue = DispatchQueue(label: "heyuc.ducker")
    private static var saved: Int?

    static func duck() {
        queue.async {
            guard saved == nil, let v = volume(), v > 12 else { return }
            saved = v
            run("set volume output volume \(max(4, v / 5))")
        }
    }

    /// Restores the volume. Waits until done, so a "volume 30" command after this isn't overwritten.
    static func restore() {
        queue.sync {
            guard let v = saved else { return }
            saved = nil
            run("set volume output volume \(v)")
        }
    }

    private static func volume() -> Int? {
        var err: NSDictionary?
        let r = NSAppleScript(source: "if output muted of (get volume settings) then return 0\nreturn output volume of (get volume settings)")?
            .executeAndReturnError(&err)
        return err == nil ? Int(r?.int32Value ?? 0) : nil
    }

    private static func run(_ script: String) {
        var err: NSDictionary?
        NSAppleScript(source: script)?.executeAndReturnError(&err)
        if let err { Log.write("Ducker: \(err)") }
    }
}

// MARK: - Files and folders

/// Moving files around by voice ("desktop ke saare screenshots ek folder mein daal do").
/// Only inside your home folder, never overwrites, never deletes, and the last move can be undone.
enum FileActions {
    private static var lastMoves: [(from: URL, to: URL)] = []
    private static var lastCreatedFolder: URL?

    static func expand(_ path: String) -> URL? {
        var p = path.trimmingCharacters(in: .whitespacesAndNewlines)
        if p.hasPrefix("~") { p = NSHomeDirectory() + p.dropFirst() }
        else if !p.hasPrefix("/") { p = NSHomeDirectory() + "/" + p }
        let url = URL(fileURLWithPath: p).standardizedFileURL
        // Stay inside the home folder.
        guard url.path.hasPrefix(NSHomeDirectory() + "/") else { return nil }
        return url
    }

    /// Files matching one or more patterns separated by "|", e.g. "~/Desktop/Screenshot*|~/Desktop/Screen Recording*".
    static func matching(_ patterns: String) -> [URL] {
        var out: [URL] = []
        for raw in patterns.split(separator: "|") {
            guard let full = expand(String(raw)) else { continue }
            let dir = full.deletingLastPathComponent()
            let glob = full.lastPathComponent.lowercased()
            let items = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
            for item in items where fnmatch(glob, item.lastPathComponent.lowercased(), 0) == 0 && !out.contains(item) {
                out.append(item)
            }
        }
        return out
    }

    /// Moves matching files into `destination` (created if needed). Returns a short summary.
    static func move(_ patterns: String, to destination: String) throws -> String {
        guard let dest = expand(destination) else { throw BoloError.message("I can only move files inside your home folder.") }
        let files = matching(patterns).filter { $0.standardizedFileURL != dest }
        guard !files.isEmpty else { throw BoloError.message("No matching files found.") }
        let fm = FileManager.default
        var created = false
        if !fm.fileExists(atPath: dest.path) {
            try fm.createDirectory(at: dest, withIntermediateDirectories: true)
            created = true
        }
        var moves: [(URL, URL)] = []
        for file in files {
            var target = dest.appendingPathComponent(file.lastPathComponent)
            var n = 2
            while fm.fileExists(atPath: target.path) {
                let base = file.deletingPathExtension().lastPathComponent
                let ext = file.pathExtension
                target = dest.appendingPathComponent(ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)")
                n += 1
            }
            do {
                try fm.moveItem(at: file, to: target)
                moves.append((file, target))
            } catch {
                Log.write("Move failed for one file: \(error.localizedDescription)")
            }
        }
        lastMoves = moves
        lastCreatedFolder = created ? dest : nil
        Log.write("Moved \(moves.count) files into a folder")
        return "Moved \(moves.count) file\(moves.count == 1 ? "" : "s") to \(dest.lastPathComponent)"
    }

    /// Puts the last moved files back where they were.
    static func undo() throws -> String {
        guard !lastMoves.isEmpty else { throw BoloError.message("Nothing to undo.") }
        let fm = FileManager.default
        var back = 0
        for (from, to) in lastMoves.reversed() where !fm.fileExists(atPath: from.path) {
            if (try? fm.moveItem(at: to, to: from)) != nil { back += 1 }
        }
        if let folder = lastCreatedFolder, (try? fm.contentsOfDirectory(atPath: folder.path).filter { $0 != ".DS_Store" })?.isEmpty == true {
            try? fm.removeItem(at: folder) // only the empty folder we created
        }
        lastMoves = []
        lastCreatedFolder = nil
        return "Put back \(back) file\(back == 1 ? "" : "s")"
    }

    static func createFolder(_ path: String) throws -> String {
        guard let url = expand(path) else { throw BoloError.message("I can only make folders inside your home folder.") }
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return "Created \(url.lastPathComponent)"
    }

    static func openFolder(_ path: String) -> Bool {
        guard let url = expand(path), FileManager.default.fileExists(atPath: url.path) else { return false }
        return NSWorkspace.shared.open(url)
    }
}

// MARK: - Chrome profiles (for the right Gmail account)

enum ChromeProfiles {
    struct Profile { let directory: String; let name: String; let email: String }

    static func all() -> [Profile] {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Google/Chrome/Local State")
        guard let data = try? Data(contentsOf: url),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let cache = (json["profile"] as? [String: Any])?["info_cache"] as? [String: [String: Any]] else { return [] }
        return cache.map { Profile(directory: $0.key, name: $0.value["name"] as? String ?? "", email: $0.value["user_name"] as? String ?? "") }
            .sorted { $0.directory < $1.directory }
    }

    /// Opens a URL in the Chrome profile signed in with `email`. Returns false if there's no such profile.
    static func open(_ url: String, email: String) -> Bool {
        guard let profile = all().first(where: { $0.email.lowercased() == email.lowercased() }) else { return false }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        p.arguments = ["-na", "Google Chrome", "--args", "--profile-directory=\(profile.directory)", url]
        do { try p.run() } catch { return false }
        Log.write("Opened Gmail in the matching Chrome profile")
        return true
    }
}

extension NSRunningApplication {
    /// The app's name without invisible characters (WhatsApp's is "\u{200E}WhatsApp", which never matched "WhatsApp").
    var cleanName: String? {
        localizedName.map { String($0.unicodeScalars.filter { $0.properties.generalCategory != .format }).trimmingCharacters(in: .whitespaces) }
    }
}
