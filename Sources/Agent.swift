import AppKit

/// Task mode: Hey UC works like a person at the keyboard. It looks at the screen, picks ONE next step,
/// does it, looks again, and repeats until the task is done (or you stop it: Esc, click the pill, "Hey UC ruko").
@MainActor
final class Agent {
    static let shared = Agent()

    /// Progress text for the pill ("Step 3 · Clicking Search").
    var onStatus: ((String) -> Void)?
    /// Finished: (success, message).
    var onFinish: ((Bool, String) -> Void)?
    private(set) var isRunning = false
    private var stopRequested = false

    private let maxSteps = 40

    func stop() {
        guard isRunning else { return }
        stopRequested = true
    }

    func run(task: String, apiKey: String, memory: [String]) async {
        guard !isRunning else { return }
        isRunning = true
        stopRequested = false
        defer { isRunning = false }
        Log.write("Task mode started")

        var history: [String] = []
        // 3.5 Flash-Lite with deep thinking: solves coding problems in ~2 s and has a big free daily quota
        // (gemini-3.6-flash allows only 20 requests a day for free: a single task would use them up).
        var gemini = GeminiClient(apiKey: apiKey, model: "gemini-3.5-flash-lite")
        gemini.thinkingLevel = "high"
        gemini.backupModels = ["gemini-flash-lite-latest", "gemini-flash-latest", "gemini-3.6-flash"]
        gemini.hedgeAfter = 12
        gemini.deadline = 60
        var noPicture = false
        // The page's full text (problem statement, editor contents…). Read up front so it understands the page at once.
        var page = await Task.detached(operation: { ScreenContext.pageText() }).value
        var pageStep = 0

        for step in 1...maxSteps {
            if stopRequested { return finish(false, "Stopped") }

            // 1. Look.
            guard var snap = await Task.detached(operation: { ScreenContext.capture(maxElements: 160) }).value else {
                return finish(false, "Can't read the screen (Accessibility off?)")
            }
            snap.image = await ScreenContext.picture(of: snap)
            if snap.image == nil, !noPicture { noPicture = true; Log.write("Task mode without screen pictures (Screen Recording not allowed)") }
            if stopRequested { return finish(false, "Stopped") }

            // 2. Decide.
            var parts: [[String: Any]] = [["text": "TASK: \(task)\n\nSTEP \(step) of at most \(maxSteps).\n\nWhat you did so far (oldest first):\n" +
                                            (history.isEmpty ? "(nothing yet)" : history.suffix(12).joined(separator: "\n")) +
                                            (page.isEmpty ? "" : "\n\n<page_text read_at_step=\"\(pageStep)\">\n\(page)\n</page_text>") +
                                            "\n\n<screen>\n\(snap.promptText)\n</screen>"]]
            if let img = snap.image {
                parts.append(["inlineData": ["mimeType": "image/jpeg", "data": img.base64EncodedString()]])
                parts.append(["text": "Above: the front window right now. For click_at, x and y are 0-1000 across this picture's width and height."])
            }
            onStatus?("Step \(step) · Thinking…")
            let reply: String
            do {
                reply = try await gemini.agentStep(system: Self.system(memory: memory), parts: parts)
            } catch {
                return finish(false, "Gemini didn't answer: \(error.localizedDescription)")
            }
            guard let data = reply.data(using: .utf8),
                  let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let action = obj["action"] as? String else {
                history.append("\(step). (reply not understood, trying again)")
                continue
            }
            let target = "\(obj["target"] ?? "")"
            let text = obj["text"] as? String ?? ""
            let why = obj["thought"] as? String ?? ""
            if stopRequested { return finish(false, "Stopped") }

            // 3. Act.
            let label = Self.describe(action, target: target, text: text, snap: snap)
            onStatus?("Step \(step) · \(label)")
            Log.write("Task step \(step): \(action) \(target.prefix(40))")
            switch action {
            case "done":
                return finish(true, text.isEmpty ? "Done" : text)
            case "ask_user", "stop":
                return finish(false, text.isEmpty ? "I need your help to continue." : text)
            case "click":
                if ScreenContext.click(target, label: text, in: snap) == nil {
                    history.append("\(step). click \(target) FAILED: no such item")
                    continue
                }
            case "click_at", "double_click_at":
                guard let x = Self.number(obj["x"]), let y = Self.number(obj["y"]) else {
                    history.append("\(step). click_at FAILED: missing x/y"); continue
                }
                let f = snap.windowFrame
                let p = CGPoint(x: f.minX + f.width * x / 1000, y: f.minY + f.height * y / 1000)
                NSRunningApplication(processIdentifier: snap.pid)?.activate()
                ScreenReader.click(CGRect(origin: p, size: .zero))
                if action == "double_click_at" { usleep(80_000); ScreenReader.click(CGRect(origin: p, size: .zero)) }
            case "drag":
                guard let x1 = Self.number(obj["x"]), let y1 = Self.number(obj["y"]),
                      let x2 = Self.number(obj["x2"]), let y2 = Self.number(obj["y2"]) else {
                    history.append("\(step). drag FAILED: missing points"); continue
                }
                let f = snap.windowFrame
                Self.drag(from: CGPoint(x: f.minX + f.width * x1 / 1000, y: f.minY + f.height * y1 / 1000),
                          to: CGPoint(x: f.minX + f.width * x2 / 1000, y: f.minY + f.height * y2 / 1000))
            case "type":
                guard !text.isEmpty else { continue }
                Paster.paste(text)
            case "write_code":
                // Replace everything in an editor: click into it, select all, paste.
                guard !text.isEmpty else { continue }
                if !target.isEmpty, Int(target) != nil {
                    if ScreenContext.click(target, label: "", in: snap) == nil { history.append("\(step). write_code FAILED: no item \(target)"); continue }
                } else if let x = Self.number(obj["x"]), let y = Self.number(obj["y"]) {
                    let f = snap.windowFrame
                    NSRunningApplication(processIdentifier: snap.pid)?.activate()
                    ScreenReader.click(CGRect(origin: CGPoint(x: f.minX + f.width * x / 1000, y: f.minY + f.height * y / 1000), size: .zero))
                }
                try? await Task.sleep(for: .milliseconds(250))
                _ = MacActions.pressKey("select_all")
                try? await Task.sleep(for: .milliseconds(120))
                Paster.paste(text)
            case "read_page":
                page = await Task.detached(operation: { ScreenContext.pageText() }).value
                pageStep = step
                if page.isEmpty { history.append("\(step). read_page FAILED: no text found (try scrolling, or use the picture)"); continue }
            case "press_key":
                if !MacActions.pressKey(target) { history.append("\(step). press_key \(target) FAILED: unknown key"); continue }
            case "scroll":
                ScreenContext.scroll(target.isEmpty ? "down" : target, amount: text, in: snap)
            case "open_app":
                if MacActions.openApp(target) == nil { history.append("\(step). open_app \(target) FAILED"); continue }
                await MacActions.waitUntilFrontmost(target)
            case "open_url":
                if !MacActions.openURL(target) { history.append("\(step). open_url FAILED"); continue }
                try? await Task.sleep(for: .seconds(1.5))
            case "wait":
                let secs = min(10, max(0.5, Double(target) ?? 2))
                try? await Task.sleep(for: .seconds(secs))
            default:
                history.append("\(step). unknown action \(action)")
                continue
            }
            history.append("\(step). \(action) \(target) \(action == "write_code" ? "(\(text.count) chars of code)" : String(text.prefix(60))) — \(why.prefix(160))")
            // Let the screen react before looking again.
            try? await Task.sleep(for: .milliseconds(action == "wait" ? 0 : 700))
        }
        finish(false, "Stopped after \(maxSteps) steps")
    }

    private func finish(_ ok: Bool, _ message: String) {
        Log.write("Task mode finished: \(ok ? "done" : "stopped")")
        onFinish?(ok, message)
    }

    // MARK: Helpers

    private static func number(_ v: Any?) -> Double? {
        if let d = v as? Double { return d }
        if let i = v as? Int { return Double(i) }
        if let s = v as? String { return Double(s) }
        return nil
    }

    private static func describe(_ action: String, target: String, text: String, snap: ScreenContext.Snapshot) -> String {
        switch action {
        case "click":
            let label = Int(target).flatMap { id in snap.elements.first { $0.id == id }?.label } ?? text
            return "Clicking \(label.prefix(24))"
        case "click_at", "double_click_at": return "Clicking"
        case "drag": return "Moving"
        case "type": return "Typing"
        case "write_code": return "Writing code"
        case "read_page": return "Reading the page"
        case "press_key": return "Pressing \(target)"
        case "scroll": return "Scrolling"
        case "open_app": return "Opening \(target)"
        case "open_url": return "Opening page"
        case "wait": return "Waiting"
        default: return "Working"
        }
    }

    private static func drag(from a: CGPoint, to b: CGPoint) {
        let src = CGEventSource(stateID: .combinedSessionState)
        CGEvent(mouseEventSource: src, mouseType: .leftMouseDown, mouseCursorPosition: a, mouseButton: .left)?.post(tap: .cghidEventTap)
        for i in 1...8 {
            let t = CGFloat(i) / 8
            let p = CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t)
            CGEvent(mouseEventSource: src, mouseType: .leftMouseDragged, mouseCursorPosition: p, mouseButton: .left)?.post(tap: .cghidEventTap)
            usleep(15_000)
        }
        CGEvent(mouseEventSource: src, mouseType: .leftMouseUp, mouseCursorPosition: b, mouseButton: .left)?.post(tap: .cghidEventTap)
    }

    static func system(memory: [String]) -> String {
        var p = """
        You are Hey UC in TASK MODE: a highly capable assistant operating the user's Mac to finish the TASK on your own, \
        the way an expert human (or Claude Code) would: understand the goal, figure things out yourself, do the work yourself, \
        and only come back to the user when it's done or truly blocked. Each turn you get the TASK, what you did so far, \
        the page's full text (<page_text>), the front window's numbered clickable items (<screen>) and, when available, a picture. \
        Reply with ONLY ONE next action as JSON:
        {"thought": "short reason", "action": "...", "target": "...", "text": "...", "x": 0, "y": 0, "x2": 0, "y2": 0}

        Actions:
        - click: target = item number from the list. Prefer this whenever the thing is in the list.
        - click_at / double_click_at: x, y = position on the picture (0-1000 across width / height). For things not in the list (game boards, canvases, icons).
        - drag: from (x, y) to (x2, y2) on the picture, e.g. moving a chess piece.
        - type: text = what to type into the focused field (click the field first).
        - write_code: REPLACE everything in a code editor with text. target = the editor's item number (or give x, y of a point inside the editor). \
        It clicks into the editor, selects all and pastes your code in one go. Use this to write a solution; never type code line by line.
        - read_page: re-read the page's full text (after the page changed: new problem, test results, error messages, scrolled content).
        - press_key: target = return, tab, escape, space, up, down, left, right, back, forward, reload, new_tab, close_tab, select_all, copy, paste, undo, save, find, home, end.
        - scroll: target = down / up / top / bottom; text = "little" or "more" or "".
        - open_app: target = app name. open_url: target = full https URL.
        - wait: target = seconds (e.g. for a page to load, code to run, or the opponent's move in a game).
        - done: the task is complete. text = one or two short sentences for the user, in their language style (Hinglish if they spoke Hinglish).
        - ask_user: you are truly blocked or need a decision only the user can make. text = a short question / what the user must do.

        How to work:
        - YOU are the brain. Do the thinking, reading, solving and writing yourself. NEVER open or use ChatGPT, Gemini, Claude.ai, Copilot, \
        Perplexity or any other AI website/app, and never copy things there, unless the TASK explicitly names that site.
        - Keep the user's exact goal. Don't shrink it (e.g. "solve" doesn't become "explain" or "copy the title").
        - Understand first: read <page_text> (use read_page if it's missing or stale). Don't copy/paste text around just to read it.
        - Coding problems (LeetCode, HackerRank, Codeforces, GeeksforGeeks, etc.): if no problem is open yet, open one (the one the user named, \
        else a suitable one from the list). Read the full statement, examples and constraints and the starter code / function signature in the editor. \
        Think carefully and write a complete, correct, efficient solution in the editor's language that keeps the exact class/function signature. \
        Put it in with write_code, then click Run, wait 3-5 seconds, read_page to check the result. If a test fails or there's an error, \
        think about why, fix the code and run again. When it passes, click Submit, wait, read_page, and if it's Accepted finish with done \
        (mention the approach and complexity in one line). If Wrong Answer / TLE, fix and resubmit (a few tries at most).
        - Look at the result of your last action before the next one. If something didn't work, try a different way; don't repeat the same failing action more than twice.
        - Never type passwords, card numbers, OTPs or other secrets: ask_user instead.
        - Never send messages or emails, post, buy, pay, delete, or accept terms unless the TASK explicitly says to do exactly that; then do it once. \
        (Running and submitting code on a practice site is fine when the task is to solve it.)
        - Never play against real people online for the user (that's cheating under fair-play rules, e.g. chess.com live games, or rated/live coding contests): \
        ask_user and offer to play against the site's computer bots / help with practice instead. Games against computer bots or the user's own practice are fine.
        - In a turn-based game: if it's the opponent's turn, wait 3 seconds. Make one good move per turn; for chess, think about the position and play a strong, legal move by dragging the piece.
        - Keep going on your own; don't ask for confirmation of normal steps. Finish with done as soon as the task is complete.
        """
        if !memory.isEmpty { p += "\n\nFacts the user taught you:\n" + memory.map { "- \($0)" }.joined(separator: "\n") }
        return p
    }
}
