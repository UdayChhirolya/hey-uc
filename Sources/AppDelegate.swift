import AppKit
import AVFoundation
import ApplicationServices
import Combine
import SwiftUI

/// Wires everything together:
///   hotkey / button → record → transcribe → clean up → paste into the focused app (or save as a note)
@MainActor final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let settings = Settings.shared
    private let notes = NotesStore.shared
    private let hotkey = HotkeyMonitor()
    private let recorder = AudioRecorder()
    private let live = LiveTranscriber()
    private let wake = WakeWordListener()
    private var wakeCapture = false // recording a "Hey UC" command
    private var lastYouTubeSearch: String?
    /// The last few commands: what was said and what Hey UC did (for learning from corrections).
    private var recentActions: [String] = []
    /// What was on screen when the command started (read in the background while you speak).
    private var screenTask: Task<ScreenContext.Snapshot?, Never>?
    private var screenSnap: ScreenContext.Snapshot?
    private var stoppedReadingForWake = false
    /// "Stay on" mode: commands without "Hey UC" until the user says "bas / ab ja sakte ho" (or 10 quiet minutes).
    private var wakeWatchdog: Timer?
    private var wakeRestarting = false
    private var lastHeard = ""  // the words of the command being run (task mode keeps them; "okay bye" check)
    private var stayAwake: Bool { wake.stayAwake }
    /// The command that interrupted reading was probably "ruko / bas": don't also pause the music.
    private var skipPauseOnce = false
    private var countdownCancelled = false
    private var countdownActive = false
    private var liveTranscript: Task<String, Never>?
    private let bar = FloatingBarController()
    private var statusItem: NSStatusItem!
    private var settingsWindow: NSWindow?
    private var notesWindow: NSWindow?
    private var cancellables = Set<AnyCancellable>()

    private enum State { case idle, recording, processing }
    private var state: State = .idle
    private var handsFree = false
    private var noteMode = false
    private var pressedAt = Date.distantPast
    private var lastQuickTap: Date?
    private var targetAppName: String?
    private var focusAtStart = FocusInspector.Snapshot(isTextField: nil, selectedText: nil)
    private var commandKeyUsed = false

    // MARK: - Launch

    func applicationDidFinishLaunching(_ notification: Notification) {
        Log.write("Hey UC started. Accessibility trusted: \(AXIsProcessTrusted())")

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        setIcon(recording: false)
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu

        bar.onClick = { [weak self] click in
            if let self, self.interceptBarClick() { return }
            switch click {
            case .main: self?.barClicked()
            case .stop: self?.finishRecording()
            case .cancel: self?.cancelRecording()
            }
        }
        bar.menuProvider = { [weak self] in self?.buildMenu(compact: true) ?? NSMenu() }
        settings.$showBar.sink { [weak self] show in show ? self?.bar.show() : self?.bar.hide() }
            .store(in: &cancellables)
        settings.$hotkey.sink { [weak self] key in
            self?.hotkey.hotkey = key
            self?.bar.model.hint = "Click or hold \(key.shortName) to dictate"
        }.store(in: &cancellables)

        settings.$contactNames.sink { [weak self] _ in
            DispatchQueue.main.async { Messenger.aliases = self?.settings.contactAliases ?? [:] }
        }.store(in: &cancellables)
        Messenger.beforeSend = { [weak self] who in await self?.sendCountdown(who) ?? true }
        ReadAloud.shared.onChange = { [weak self] reading in
            guard let self else { return }
            // While Hey UC is talking, its own voice must never trigger "Hey UC" (unless echo cancellation removes it).
            self.wake.muted = reading && !self.wake.echoActive
            if reading {
                if !self.bar.isVisible { self.bar.show() }
                self.bar.set(.speaking)
            } else if self.bar.model.phase == .speaking {
                self.bar.set(.idle)
                if !self.settings.showBar { self.bar.hide() }
            }
        }
        bar.onModeSwipe = { [weak self] up in self?.switchMode(toEnglish: up) }
        hotkey.onToggleMode = { [weak self] in self?.switchMode(toEnglish: nil) }
        bar.showMode(settings.scriptStyle.tag, up: true)
        settings.$scriptStyle.sink { [weak self] style in
            self?.bar.showMode(style.tag, up: style.isEnglish)
        }.store(in: &cancellables)
        hotkey.onReadAloud = { [weak self] in
            Task { @MainActor in await self?.readAloudShortcut() }
        }

        // Live text: every mic buffer also goes to Apple's on-device recognizer.
        recorder.onBuffer = { [live] buffer in live.feed(buffer) }
        live.onUpdate = { [weak self] text in
            guard let self, self.settings.liveText, self.state != .idle else { return }
            self.bar.model.liveText = text
        }
        settings.$language.removeDuplicates().sink { [weak self] lang in
            guard let self else { return }
            Task { await self.live.prepare(localeID: lang) }
        }.store(in: &cancellables)

        // "Hey UC" wake word.
        wake.onWake = { [weak self] in self?.wakeHeard() }
        wake.onCommand = { [weak self] url, duration, heard in self?.wakeCommandReady(url, duration: duration, heard: heard) }
        wake.onNoCommand = { [weak self] in
            guard let self else { return }
            self.wakeCapture = false
            Ducker.restore()
            Log.write("Heard “Hey UC” but no voice after it for 6 s: gave up")
            self.finish(with: .error("Heard “Hey UC” but no command."))
        }
        settings.$wakeWord.combineLatest(settings.$language, settings.$echoCancel).sink { [weak self] on, lang, echo in
            guard let self else { return }
            self.wake.stop()
            self.wake.echoCancel = echo
            if on {
                Task { @MainActor in
                    // Touching the mic before permission is granted freezes the app until the popup is answered.
                    if AVCaptureDevice.authorizationStatus(for: .audio) != .authorized {
                        guard await AVCaptureDevice.requestAccess(for: .audio) else {
                            Log.write("Hey UC wake word off: microphone not allowed")
                            return
                        }
                    }
                    await self.wake.start(localeID: lang)
                }
            }
        }.store(in: &cancellables)

        // Watchdog: if listening for "Hey UC" ever stops by itself (mic grabbed by another app, a failed restart),
        // switch it back on within a few seconds.
        wakeWatchdog = Timer.scheduledTimer(withTimeInterval: 8, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                // Running but deaf (mic switched, no audio, speech engine stuck): fix it.
                if let self, self.settings.wakeWord, self.wake.isRunning, !self.wakeRestarting, self.state == .idle,
                   let problem = self.wake.checkHealth() {
                    self.wakeRestarting = true
                    Log.write("Hey UC wasn't hearing (\(problem)): restarting the mic")
                    Task { @MainActor in
                        let stay = self.wake.stayAwake
                        self.wake.stop()
                        try? await Task.sleep(for: .milliseconds(300))
                        await self.wake.start(localeID: self.settings.language)
                        self.wake.stayAwake = stay
                        self.wakeRestarting = false
                    }
                    return
                }
                guard let self, self.settings.wakeWord, !self.wake.isRunning, !self.wakeRestarting, self.state == .idle,
                      AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { return }
                self.wakeRestarting = true
                Log.write("Hey UC wasn't listening: restarting the mic")
                Task { @MainActor in
                    let stay = self.wake.stayAwake
                    await self.wake.start(localeID: self.settings.language)
                    self.wake.stayAwake = stay
                    self.wakeRestarting = false
                }
            }
        }

        hotkey.onPress = { [weak self] shift in self?.hotkeyPressed(shift: shift) }
        hotkey.onRelease = { [weak self] in self?.hotkeyReleased() }
        hotkey.onEscape = { [weak self] in
            guard let self else { return }
            if self.countdownActive { self.countdownCancelled = true; return }
            if Agent.shared.isRunning { Agent.shared.stop(); return }
            if ReadAloud.shared.isReading { ReadAloud.shared.stop(); return }
            self.cancelRecording()
        }
        hotkey.start()

        Permissions.requestAll()
        // Without Accessibility nothing can be pasted, so walk the user through setup until it's on.
        if !AXIsProcessTrusted() || !settings.onboarded {
            settings.onboarded = true
            openSettings(tab: "setup")
        } else if settings.engine == .gemini && settings.geminiKey.isEmpty {
            openSettings(tab: "ai")
        }
    }

    // MARK: - Triggers

    /// Hold = push-to-talk. Double-tap = hands-free. Shift held while pressing = voice note.
    private func hotkeyPressed(shift: Bool) {
        if wakeCapture { wake.endCapture(); return } // Fn while a "Hey UC" command is recording = done talking
        switch state {
        case .recording where handsFree:
            finishRecording()
        case .idle:
            startRecording(note: shift)
        default:
            break
        }
    }

    private func hotkeyReleased() {
        guard state == .recording, !handsFree else { return }
        let held = Date().timeIntervalSince(pressedAt)
        if held >= 0.3 {
            finishRecording()
            return
        }
        if let last = lastQuickTap, Date().timeIntervalSince(last) < 0.6 {
            handsFree = true
            lastQuickTap = nil
            bar.set(.handsFree)
        } else {
            lastQuickTap = Date()
            cancelRecording(silent: true)
        }
    }

    /// Clicking the floating button toggles hands-free dictation.
    private func barClicked() {
        if wakeCapture { wake.endCapture(); return }
        switch state {
        case .idle:
            startRecording(note: false)
            handsFree = true
            bar.set(.handsFree)
        case .recording:
            finishRecording()
        case .processing:
            break
        }
    }

    @objc private func startVoiceNote() {
        guard state == .idle else { return }
        startRecording(note: true)
        handsFree = true
        bar.set(.handsFree)
    }

    // MARK: - Recording

    private func startRecording(note: Bool) {
        ReadAloud.shared.stop()
        do {
            if wake.echoActive, let format = wake.monoFormat {
                // One mic client only: with echo cancellation on, take the listener's cleaned audio.
                try recorder.startExternal(format: format)
                let recorder = self.recorder
                wake.tap = { buffer in recorder.feed(buffer) }
            } else {
                try recorder.start()
            }
        } catch {
            Log.write("Recorder failed: \(error.localizedDescription)")
            showError(error.localizedDescription)
            return
        }
        state = .recording
        handsFree = false
        noteMode = note
        pressedAt = Date()
        targetAppName = NSWorkspace.shared.frontmostApplication?.cleanName
        commandKeyUsed = false
        if useGroq { GroqClient.warmUp(apiKey: settings.whisperKey) }
        else if settings.engine == .gemini { GeminiClient.warmUp(apiKey: settings.geminiKey) }
        // Look at the focused text box now, before anything changes.
        focusAtStart = FocusInspector.snapshot()
        screenTask = nil
        live.start(contextualStrings: settings.dictionaryWords)
        wake.suspend()
        play("Tink")
        if settings.duckAudio { Ducker.duck() }
        setIcon(recording: true)
        if !bar.isVisible { bar.show() }
        bar.model.noteMode = note
        bar.set(.recording)
        bar.startLevels { [weak self] in self?.recorder.level() ?? 0 }
    }

    @objc private func cancelRecording(silent: Bool = false) {
        if wakeCapture {
            wake.cancelCapture()
            wakeCapture = false
            resetToIdle()
            wake.resume()
            if !silent { play("Funk") }
            return
        }
        guard state == .recording else { return }
        wake.tap = nil
        recorder.cancel()
        live.cancel()
        resetToIdle()
        if !silent { play("Funk") }
    }

    // MARK: - "Hey UC"

    private func wakeHeard() {
        if Agent.shared.isRunning { Agent.shared.stop() } // "Hey UC ruko" while it works
        if ReadAloud.shared.isReading {
            ReadAloud.shared.stop()
            stoppedReadingForWake = true
        } else {
            stoppedReadingForWake = false
        }
        guard state == .idle else { Log.write("“Hey UC” ignored: busy (\(state))"); wake.cancelCapture(); return }
        wakeCapture = true
        state = .recording
        targetAppName = NSWorkspace.shared.frontmostApplication?.cleanName
        focusAtStart = FocusInspector.snapshot()
        if useGroq { GroqClient.warmUp(apiKey: settings.whisperKey) } else { GeminiClient.warmUp(apiKey: settings.geminiKey) }
        readScreen()
        if !stayAwake { play("Glass") }
        if settings.duckAudio { Ducker.duck() }
        setIcon(recording: true)
        if !bar.isVisible { bar.show() }
        bar.model.noteMode = false
        bar.model.commandMode = true
        bar.set(.handsFree)
        bar.startLevels { [weak self] in self?.wake.level ?? 0 }
    }

    private func wakeCommandReady(_ audio: URL, duration: TimeInterval, heard: String) {
        guard wakeCapture else { try? FileManager.default.removeItem(at: audio); return }
        wakeCapture = false
        Ducker.restore()
        bar.stopLevels()
        setIcon(recording: false)
        if !stayAwake { play("Pop") }
        state = .processing
        bar.set(.processing)
        let appName = targetAppName, focus = focusAtStart
        // "Hey UC ruko / bas" while it was reading: reading has already stopped, don't also pause the music.
        if stayAwake, heard.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: " ").isEmpty {
            try? FileManager.default.removeItem(at: audio)
            Log.write("Stay-on: sound without words, ignored")
            return finishQuietly()
        }
        if stoppedReadingForWake, FastCommands.match(heard)?.first?.target == "play_pause" || heard.split(separator: " ").count <= 1 {
            stoppedReadingForWake = false
            try? FileManager.default.removeItem(at: audio)
            return finish(with: .done("Stopped reading"))
        }
        skipPauseOnce = stoppedReadingForWake
        stoppedReadingForWake = false
        // Simple commands ("Chrome kholo", "volume kam karo", "pause") run instantly, without the internet.
        if let steps = FastCommands.match(heard) {
            try? FileManager.default.removeItem(at: audio)
            Log.write("Instant command → \(steps.map { "\($0.action.rawValue)(\($0.target))" }.joined(separator: ", "))")
            lastHeard = heard
            Task { @MainActor in
                await runSteps(steps, focus: focus)
                record(heard: heard, steps: steps)
            }
            return
        }
        Task { @MainActor in
            defer { try? FileManager.default.removeItem(at: audio) }
            await runCommand(audio, duration: duration, appName: appName, focus: focus, heard: heard)
        }
    }

    /// Keeps the last 15 dictations (audio + what was typed) on this Mac only, so accuracy can be checked against what was really said.
    static func keepSample(_ audio: URL, text: String) {
        let fm = FileManager.default
        guard let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return }
        let dir = base.appendingPathComponent("HeyUC/samples", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        try? fm.copyItem(at: audio, to: dir.appendingPathComponent("\(stamp).\(audio.pathExtension.isEmpty ? "wav" : audio.pathExtension)"))
        try? text.write(to: dir.appendingPathComponent("\(stamp).txt"), atomically: true, encoding: .utf8)
        let files = ((try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []).sorted { $0.lastPathComponent < $1.lastPathComponent }
        if files.count > 30 { files.prefix(files.count - 30).forEach { try? fm.removeItem(at: $0) } }
    }

    private func resetToIdle() {
        Ducker.restore()
        bar.stopLevels()
        bar.set(.idle)
        bar.model.noteMode = false
        if !settings.showBar { bar.hide() }
        setIcon(recording: false)
        state = .idle
        handsFree = false
        bar.model.commandMode = false
        wake.resume()
    }

    private func finishRecording() {
        guard state == .recording else { return }
        Ducker.restore()
        bar.stopLevels()
        setIcon(recording: false)
        wake.tap = nil
        guard let (audio, duration) = recorder.stop(), duration >= 0.3 else {
            live.cancel()
            resetToIdle()
            return
        }
        let live = self.live
        liveTranscript = Task { await live.finish() }
        play("Pop")
        state = .processing
        bar.set(.processing)

        let appName = targetAppName
        let asNote = noteMode
        let focus = focusAtStart
        let forceCommand = commandKeyUsed || hotkey.controlUsed
        let started = Date()
        Task { @MainActor in
            defer { try? FileManager.default.removeItem(at: audio) }
            do {
                if asNote {
                    let result = try await transcribe(audio, appName: "a personal notes app", note: true)
                    let text = result.polished ? result.text : await cleanUp(result.text, appName: "a personal notes app", note: true)
                    guard !text.isEmpty else { return finish(with: .error("Didn't catch that. Try again a little louder.")) }
                    saveNote(text)
                    return
                }
                if forceCommand {
                    return await runCommand(audio, duration: duration, appName: appName, focus: focus)
                }
                let text = try await dictate(audio, appName: appName)
                Log.write(String(format: "Dictated %.1fs of audio in %.1fs → %d chars", duration, Date().timeIntervalSince(started), text.count))
                Self.keepSample(audio, text: text)
                guard !text.isEmpty else { return finish(with: .error("Didn't catch that. Try again a little louder.")) }
                deliver(text, focus: focus)
            } catch {
                Log.write("Transcription failed: \(error.localizedDescription)")
                finish(with: .error(error.localizedDescription))
            }
        }
    }

    /// Fn dictation: audio → clean text (no commands).
    private func dictate(_ audio: URL, appName: String?) async throws -> String {
        let result = try await transcribe(audio, appName: appName, note: false)
        return result.polished ? result.text : await cleanUp(result.text, appName: appName, note: false)
    }

    // MARK: - Commands ("Hey UC …" or Control + Fn)

    /// Starts reading the front window in the background (called the moment a command starts).
    private func readScreen() {
        guard settings.screenAware else { screenTask = nil; return }
        screenTask = Task.detached(priority: .userInitiated) {
            guard var snap = ScreenContext.capture() else { return nil }
            snap.image = await ScreenContext.picture(of: snap)
            return snap
        }
    }

    /// "… Hey UC Chrome kholo" → "Chrome kholo".
    static func afterWake(_ text: String) -> String {
        guard let r = WakeWordListener.findWake(in: text) else { return text }
        return String(text[r.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
    }

    private func runCommand(_ audio: URL, duration: TimeInterval, appName: String?, focus: FocusInspector.Snapshot, heard: String = "") async {
        let started = Date()
        guard !settings.geminiKey.isEmpty || !settings.whisperKey.isEmpty else {
            return finish(with: .error("Voice commands need the Gemini key (Settings → AI)."))
        }
        if screenTask == nil { readScreen() } // Control + Fn commands
        screenSnap = await screenTask?.value
        screenTask = nil
        let context = CommandContext(style: settings.scriptStyle, appName: appName, dictionary: settings.dictionaryWords,
                                     snippets: settings.snippetPairs, textFieldFocused: focus.isTextField,
                                     selectedText: focus.selectedText, lastYouTubeSearch: lastYouTubeSearch,
                                     memory: settings.memoryFacts,
                                     lastAction: recentActions.isEmpty ? nil : recentActions.joined(separator: "\n"),
                                     screen: screenSnap?.promptText, screenImage: screenSnap?.image, awake: stayAwake)
        do {
            var gemini = GeminiClient(apiKey: settings.geminiKey, model: settings.geminiModel)
            gemini.deadline = 7
            var result: CommandResult
            var viaGroq: CommandResult?
            if useGroq || (GeminiClient.allExhausted(primary: settings.geminiModel) && !settings.whisperKey.isEmpty) {
                do {
                    let spoken = try await groq.transcribe(audio, prompt: "Hey UC, " + whisperHint)
                    viaGroq = try await groq.command(text: Self.afterWake(spoken), context: context)
                } catch {
                    Log.write("Groq command failed (\(error.localizedDescription)), using Gemini")
                }
            }
            if let viaGroq {
                result = viaGroq
            } else {
            do {
                result = try await gemini.command(audio, context: context)
            } catch {
                // Gemini didn't take the audio: use what the Mac heard, as text.
                var spoken = heard
                if spoken.isEmpty { spoken = await liveTranscript?.value ?? "" }
                guard !spoken.isEmpty else { throw error }
                Log.write("Command from on-device text (Gemini audio unavailable)")
                gemini.deadline = 8
                do {
                    result = try await gemini.command(text: spoken, context: context)
                } catch {
                    // Gemini is out (daily limit, outage): Groq understands the words instead.
                    guard !settings.whisperKey.isEmpty else { throw error }
                    Log.write("Gemini unavailable, command via Groq")
                    result = try await groq.command(text: Self.afterWake(spoken), context: context)
                }
            }
            }
            let steps = result.steps
            Log.write("Command heard: “\(result.heard.prefix(80))”")
            Log.write(String(format: "Command (%.1fs audio) understood in %.1fs → %@", duration, Date().timeIntervalSince(started),
                             steps.map { "\($0.action.rawValue)(\($0.target))" }.joined(separator: ", ")))
            if steps.isEmpty && stayAwake { return finishQuietly() } // not meant for Hey UC (video, people talking)
            guard !steps.isEmpty else { return finish(with: .error(result.heard.isEmpty ? "Didn't catch a command. Say “Hey UC” and then what to do." : "Can't do “\(result.heard.prefix(40))” yet")) }
            lastHeard = result.heard.isEmpty ? heard : result.heard
            await runSteps(steps, focus: focus)
            record(heard: result.heard, steps: steps)
        } catch {
            Log.write("Command failed: \(error.localizedDescription)")
            finish(with: .error(error.localizedDescription))
        }
    }

    /// Keeps the last 3 commands so Gemini can see what went wrong when the user corrects it.
    private func record(heard: String, steps: [VoiceStep]) {
        let did = steps.map { s -> String in
            var d = s.action.rawValue
            if !s.target.isEmpty { d += " “\(s.target)”" }
            if !s.text.isEmpty, s.action != .answer { d += " text “\(s.text.prefix(60))”" }
            if s.action.rawValue.hasPrefix("whatsapp") { d += " → opened \(Messenger.lastResolution)" }
            return d
        }.joined(separator: "; ")
        recentActions.append("User said “\(heard)” → Hey UC did: \(did)")
        if recentActions.count > 3 { recentActions.removeFirst() }
    }

    /// Does each step in order. Remembers which browser was opened so "Chrome kholo aur YouTube pe…" lands in Chrome.
    private func runSteps(_ steps: [VoiceStep], focus: FocusInspector.Snapshot) async {
        var browser: String?
        var done: [String] = []
        var lastFocus = focus

        for (i, step) in steps.enumerated() {
            let isLast = i == steps.count - 1
            switch step.action {
            case .open_app:
                guard let opened = MacActions.openApp(step.target) else {
                    return finish(with: .error("Couldn't find an app called “\(step.target)”."))
                }
                if MacActions.browserNames.contains(opened.lowercased()) { browser = opened }
                done.append("Opened \(opened)")
                if !isLast { await MacActions.waitUntilFrontmost(opened) }
                lastFocus = FocusInspector.Snapshot(isTextField: nil, selectedText: nil)

            case .quit_app:
                guard let closed = MacActions.quitApp(step.target) else {
                    return finish(with: .error("“\(step.target)” isn't open."))
                }
                done.append("Closed \(closed)")

            case .open_url:
                guard MacActions.openURL(step.target, browser: browser) else {
                    return finish(with: .error("Couldn't open \(step.target)"))
                }
                done.append("Opened \(URL(string: step.target)?.host ?? "website")")
                if !isLast { try? await Task.sleep(for: .seconds(0.8)) }

            case .youtube_play:
                let query = step.target.isEmpty ? step.text : step.target
                lastYouTubeSearch = query
                _ = await MacActions.youtubePlay(query, browser: browser)
                done.append("Playing on YouTube")
                if !isLast { try? await Task.sleep(for: .seconds(2)) }

            case .web_search:
                if step.text.lowercased().contains("youtube") { lastYouTubeSearch = step.target }
                MacActions.webSearch(step.target.isEmpty ? step.text : step.target, site: step.text, browser: browser)
                done.append(step.text.lowercased().contains("youtube") ? "Searching YouTube" : "Searching")
                if !isLast { try? await Task.sleep(for: .seconds(0.8)) }

            case .type_text:
                guard !step.text.isEmpty else { continue }
                if isLast {
                    return deliver(step.text, focus: lastFocus.isTextField == false && i > 0
                                   ? FocusInspector.Snapshot(isTextField: nil, selectedText: nil) : lastFocus)
                }
                Paster.paste(step.text)
                notes.add(step.text, kind: .dictation)
                settings.countWords(step.text)
                try? await Task.sleep(for: .milliseconds(400))
                done.append("Typed")

            case .press_key where step.target == "play_pause" && skipPauseOnce:
                skipPauseOnce = false
                done.append("Stopped reading")

            case .press_key where step.target == "play_pause":
                MacActions.playPause()
                done.append("Play / pause")

            case .press_key:
                guard MacActions.pressKey(step.target) else { continue }
                done.append(step.target.replacingOccurrences(of: "_", with: " ").capitalized)
                try? await Task.sleep(for: .milliseconds(isLast ? 0 : 500))

            case .replace_selection:
                guard !step.text.isEmpty else { continue }
                return deliver(step.text, focus: FocusInspector.Snapshot(isTextField: true, selectedText: nil), label: "Replaced")

            case .set_language:
                let t = step.target.lowercased()
                let style: ScriptStyle = t.contains("polish") ? .polish : t.contains("eng") ? .english : (t.contains("deva") || t.contains("hindi")) ? .devanagari : .roman
                settings.scriptStyle = style
                done.append("Now writing in \(style.shortTitle)")

            case .set_volume:
                done.append(MacActions.setVolume(step.target))

            case .add_reminder:
                do {
                    let when = try await MacActions.addReminder(title: step.text.isEmpty ? step.target : step.text, due: step.target)
                    done.append("Reminder set\(when)")
                } catch {
                    return finish(with: .error(error.localizedDescription))
                }

            case .paste_last:
                guard let last = notes.recentDictations.first?.text else { return finish(with: .error("Nothing dictated yet.")) }
                return deliver(last, focus: lastFocus, record: false)

            case .save_note:
                let note = notes.add(step.text.isEmpty ? step.target : step.text, kind: .note)
                notes.selection = note.id
                done.append("Saved to Notes")

            case .ask_notes:
                let question = step.target.isEmpty ? step.text : step.target
                let corpus = notes.notes.prefix(150).map { n in
                    "[\(n.kind == .note ? "note" : "dictation") · \(n.created.formatted(date: .abbreviated, time: .shortened))]\n\(n.text)"
                }.joined(separator: "\n\n")
                do {
                    let answer = try await GeminiClient(apiKey: settings.geminiKey, model: settings.geminiModel)
                        .answerFromNotes(question, notes: String(corpus.prefix(60000)), style: settings.scriptStyle)
                    AnswerPanel.shared.show(title: "From your notes: \(question)", text: answer)
                    done.append("Answered")
                } catch {
                    return finish(with: .error(error.localizedDescription))
                }

            case .answer:
                AnswerPanel.shared.show(title: "Hey UC", text: step.text)
                if settings.speakAnswers { speak(step.text) }
                done.append("Answered")

            case .read_aloud:
                let text = await textToRead(step.target, given: step.text, focus: focus)
                guard !text.isEmpty else {
                    return finish(with: .error(step.target == "selection" ? "Select some text first, then say “padh ke sunao”." : "Nothing to read here."))
                }
                finish(with: .done("Reading"))
                speak(text)
                return

            case .agent_task:
                var task = step.target.isEmpty ? step.text : step.target
                if !lastHeard.isEmpty { task += "\n(The user's exact words: \"\(lastHeard)\")" }
                startAgent(task)
                return

            case .stay_awake:
                let on = step.target.lowercased() != "off"
                // Only "okay bye" switches stay-on mode off; anything else (a song, "bas", "ruko") must not.
                if !on, wake.stayAwake, !FastCommands.isOkayBye(lastHeard) {
                    Log.write("Stay-on: ignored “off” without “okay bye”")
                    continue
                }
                setStayAwake(on)
                done.append(on ? "Listening · say “okay bye” when done" : "Okay, bye")

            case .stop_reading:
                ReadAloud.shared.stop()
                done.append("Stopped reading")

            case .remember:
                guard !step.text.isEmpty else { continue }
                settings.remember(step.text)
                Log.write("Learned a new fact (\(settings.memoryFacts.count) total)")
                done.append("Got it, I'll remember")

            case .forget:
                let n = settings.forget(step.target.isEmpty ? step.text : step.target)
                done.append(n > 0 ? "Forgot \(n) thing\(n == 1 ? "" : "s")" : "Nothing to forget")

            case .click:
                guard let what = ScreenContext.click(step.target, label: step.text, in: screenSnap) else {
                    return finish(with: .error("Couldn't find that on the screen"))
                }
                done.append("Clicked \(what.prefix(30))")
                lastFocus = FocusInspector.Snapshot(isTextField: nil, selectedText: nil)
                try? await Task.sleep(for: .milliseconds(isLast ? 0 : 500))

            case .scroll:
                ScreenContext.scroll(step.target, amount: step.text, in: screenSnap)
                done.append("Scrolled \(step.target)")

            case .move_files:
                do { done.append(try FileActions.move(step.text, to: step.target)) }
                catch { return finish(with: .error(error.localizedDescription)) }

            case .undo_files:
                do { done.append(try FileActions.undo()) }
                catch { return finish(with: .error(error.localizedDescription)) }

            case .create_folder:
                do { done.append(try FileActions.createFolder(step.target)) }
                catch { return finish(with: .error(error.localizedDescription)) }

            case .open_folder:
                guard FileActions.openFolder(step.target) else { return finish(with: .error("Couldn't find the folder \(step.target)")) }
                done.append("Opened \(URL(fileURLWithPath: step.target).lastPathComponent)")

            case .compose_email:
                let parts = step.target.components(separatedBy: "|from:")
                let to = parts[0].trimmingCharacters(in: .whitespaces)
                let from = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespaces) : ""
                let body = step.text.components(separatedBy: "\n\n")
                let subject = body.first ?? ""
                let rest = body.dropFirst().joined(separator: "\n\n")
                var c = URLComponents(string: "https://mail.google.com/mail/")!
                c.queryItems = [.init(name: "view", value: "cm"), .init(name: "fs", value: "1"), .init(name: "to", value: to),
                                .init(name: "su", value: subject), .init(name: "body", value: rest)]
                if from.contains("@") { c.queryItems?.append(.init(name: "authuser", value: from)) }
                guard let url = c.url?.absoluteString, MacActions.openURL(url, browser: browser) else {
                    return finish(with: .error("Couldn't open Gmail"))
                }
                done.append("Email ready · review and click Send")

            case .call:
                do {
                    let who = try await Messenger.call(step.target, how: step.text)
                    done.append("Calling \(who)")
                } catch {
                    return finish(with: .error(error.localizedDescription))
                }

            case .whatsapp_draft, .whatsapp_send, .imessage_draft, .imessage_send:
                let send = step.action == .whatsapp_send || step.action == .imessage_send
                do {
                    let who = step.action.rawValue.hasPrefix("whatsapp")
                        ? try await Messenger.whatsApp(to: step.target, text: step.text, send: send)
                        : try await Messenger.iMessage(to: step.target, text: step.text, send: send)
                    if !step.text.isEmpty { notes.add(step.text, kind: .dictation); settings.countWords(step.text) }
                    done.append(send ? "Sent to \(who)" : step.text.isEmpty ? "Opened \(who)'s chat" : "Written to \(who) · press Return to send")
                } catch {
                    return finish(with: .error(error.localizedDescription))
                }
            }
        }
        finish(with: .done(done.last ?? "Done"))
    }

    /// Types the text where the cursor is. If no text box is focused, it goes to the clipboard instead.
    private func deliver(_ text: String, focus: FocusInspector.Snapshot, label: String = "Pasted", record: Bool = true) {
        if record {
            notes.add(text, kind: .dictation)
            settings.countWords(text)
        }
        let canPaste = AXIsProcessTrusted() || CGPreflightPostEventAccess()
        if focus.isTextField == false || !canPaste {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            if !canPaste {
                Log.write("Paste skipped: Accessibility not granted")
                finish(with: .error("Copied to clipboard (⌘V). Turn on Accessibility for auto-paste."))
                openSettings(tab: "setup")
            } else {
                finish(with: .done("Copied · ⌘V to paste"))
            }
            return
        }
        // Not sure there's a text box? Paste anyway, and also leave the text on the clipboard.
        Paster.paste(text, restoreClipboard: focus.isTextField == true)
        finish(with: .done(label))
    }

    private func saveNote(_ text: String) {
        let note = notes.add(text, kind: .note)
        notes.filter = .note
        notes.selection = note.id
        settings.countWords(text)
        finish(with: .done("Saved to Notes"))
    }

    // MARK: - Task mode

    private func startAgent(_ task: String) {
        guard !task.isEmpty else { return finish(with: .error("What should I do?")) }
        if !CGPreflightScreenCaptureAccess() {
            // Pictures of the screen make task mode much better (games, canvases). Asked once; works without too.
            CGRequestScreenCaptureAccess()
        }
        finish(with: .countdown("Working on it…"))
        let agent = Agent.shared
        agent.onStatus = { [weak self] status in self?.bar.set(.countdown(String(status.prefix(40)))) }
        agent.onFinish = { [weak self] ok, message in
            guard let self else { return }
            self.bar.set(ok ? .done(String(message.prefix(60))) : .error(message), resetAfter: ok ? 3 : 6)
            if ok, self.settings.speakAnswers { self.speak(message) }
            if !ok { self.play("Funk") }
        }
        let key = settings.geminiKey, memory = settings.memoryFacts
        Task { @MainActor in await agent.run(task: task, apiKey: key, memory: memory) }
    }

    // MARK: - Stay on

    private func setStayAwake(_ on: Bool) {
        guard on != wake.stayAwake || on else { return }
        if on && !wake.isRunning {
            showError("Turn on “Listen for Hey UC” in Settings first.")
            return
        }
        wake.stayAwake = on
        bar.model.awake = on
        // While it listens without "Hey UC", remove the Mac's own sound (songs, videos) from the mic,
        // so only your voice can trigger it. Fn dictation shares that clean audio meanwhile.
        setEchoCancel(on || settings.echoCancel)
        Log.write(on ? "Stay-on mode ON" : "Stay-on mode OFF")
    }

    private func setEchoCancel(_ on: Bool) {
        guard wake.echoCancel != on || wake.echoActive != on else { return }
        wakeRestarting = true
        Task { @MainActor in
            defer { wakeRestarting = false }
            let stay = wake.stayAwake
            wake.stop()
            wake.echoCancel = on
            try? await Task.sleep(for: .milliseconds(300)) // let the mic settle after echo cancellation switches
            await wake.start(localeID: settings.language)
            wake.stayAwake = stay
            Log.write("Echo cancellation \(wake.echoActive ? "on" : "off") (stay-on: \(stay))")
        }
    }

    // MARK: - Read aloud

    private func speak(_ text: String) {
        ReadAloud.shared.azureKey = settings.azureSpeechKey
        ReadAloud.shared.azureRegion = settings.azureRegion
        ReadAloud.shared.read(text, apiKey: settings.geminiKey, natural: settings.naturalVoice, voice: settings.voiceName)
    }

    /// Control + Option + R: reads the selection (or, with nothing selected, the front window). Again to stop.
    private func readAloudShortcut() async {
        if ReadAloud.shared.isReading { ReadAloud.shared.stop(); return }
        var text = await textToRead("selection", given: "", focus: FocusInspector.snapshot())
        if text.isEmpty { text = ScreenContext.visibleText() }
        guard !text.isEmpty else { return showError("Select some text to read aloud.") }
        speak(text)
    }

    @objc private func readSelectionFromMenu() { Task { @MainActor in await readAloudShortcut() } }
    @objc private func stopReadingFromMenu() { ReadAloud.shared.stop() }

    private func textToRead(_ source: String, given: String, focus: FocusInspector.Snapshot) async -> String {
        switch source.lowercased() {
        case "text": return given
        case "clipboard": return NSPasteboard.general.string(forType: .string) ?? ""
        case "screen": return ScreenContext.visibleText()
        default:
            if let s = focus.selectedText, !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return s }
            // Apps that don't share their selection (Chrome, Electron apps like Claude): copy it, then restore the clipboard.
            let pb = NSPasteboard.general
            let saved = pb.pasteboardItems?.map { item in item.types.reduce(into: [NSPasteboard.PasteboardType: Data]()) { $0[$1] = item.data(forType: $1) } } ?? []
            let before = pb.changeCount
            _ = MacActions.pressKey("copy")
            try? await Task.sleep(for: .milliseconds(250))
            guard pb.changeCount != before, let copied = pb.string(forType: .string) else {
                return source.lowercased() == "selection" ? "" : ScreenContext.visibleText()
            }
            pb.clearContents()
            pb.writeObjects(saved.map { dict in
                let item = NSPasteboardItem()
                for (type, data) in dict { item.setData(data, forType: type) }
                return item
            })
            return copied
        }
    }

    // MARK: - Send countdown

    /// "Sending to Dheeraj · 3" on the pill; click it or press Esc to keep the message as a draft.
    private func sendCountdown(_ who: String) async -> Bool {
        guard settings.confirmSend else { return true }
        countdownCancelled = false
        countdownActive = true
        defer { countdownActive = false }
        if !bar.isVisible { bar.show() }
        for n in stride(from: 3, through: 1, by: -1) {
            bar.set(.countdown("Sending to \(who.prefix(18)) · \(n)"))
            for _ in 0..<10 {
                try? await Task.sleep(for: .milliseconds(100))
                if countdownCancelled {
                    bar.set(.done("Not sent · still in the box"), resetAfter: 2)
                    Log.write("Send cancelled by the user")
                    return false
                }
            }
        }
        bar.set(.processing)
        return true
    }

    /// Clicks on the pill while it's reading or counting down.
    private func interceptBarClick() -> Bool {
        if Agent.shared.isRunning { Agent.shared.stop(); return true }
        if countdownActive { countdownCancelled = true; return true }
        if ReadAloud.shared.isReading { ReadAloud.shared.stop(); return true }
        return false
    }

    /// Back to listening without any message (stay-on mode, speech wasn't a command).
    private func finishQuietly() {
        skipPauseOnce = false
        state = .idle
        wakeCapture = false
        bar.model.commandMode = false
        wake.resume()
        bar.set(.idle)
    }

    private func finish(with phase: BarModel.Phase) {
        skipPauseOnce = false
        state = .idle
        wakeCapture = false
        bar.model.commandMode = false
        wake.resume()
        handsFree = false
        bar.model.noteMode = false
        if !bar.isVisible { bar.show() }
        if case .error = phase { play("Funk") }
        bar.set(phase, resetAfter: { if case .error = phase { return 4 } else { return 1.2 } }())
        if !settings.showBar {
            DispatchQueue.main.asyncAfter(deadline: .now() + 4.2) { [weak self] in
                guard let self, self.state == .idle, !self.settings.showBar, !ReadAloud.shared.isReading else { return }
                self.bar.hide()
            }
        }
    }

    private func showError(_ message: String) {
        if !bar.isVisible { bar.show() }
        bar.set(.error(message), resetAfter: 4)
    }

    private func transcribe(_ audio: URL, appName: String?, note: Bool) async throws -> (text: String, polished: Bool) {
        let words = settings.dictionaryWords
        // Gemini's free limit is used up: don't wait on it at all, Groq does it in ~1 s.
        let geminiOut = settings.engine == .gemini && GeminiClient.allExhausted(primary: note ? "gemini-3.6-flash" : settings.geminiModel)
        if (useGroq || geminiOut), !settings.whisperKey.isEmpty, let text = await groqText(audio, appName: appName, note: note) { return (text, true) }
        switch settings.engine {
        case .gemini where !settings.geminiKey.isEmpty:
            do {
                // Notes are saved, not pasted, so they can use a slightly bigger model that structures better.
                let model = note ? "gemini-3.6-flash" : settings.geminiModel
                // Normally ~2 s. If Gemini hangs, don't make the user wait: switch to the backup quickly.
                let seconds = Double((try? FileManager.default.attributesOfItem(atPath: audio.path)[.size] as? Int) ?? 0) / 32_000
                var gemini = GeminiClient(apiKey: settings.geminiKey, model: model)
                gemini.deadline = min(12, 5 + seconds * 0.15)
                let text = try await gemini
                    .transcribe(audio, style: settings.scriptStyle, appName: appName, dictionary: words, snippets: settings.snippetPairs, note: note)
                return (text, true)
            } catch {
                Log.write("Gemini audio unavailable (\(error.localizedDescription)), using the backup")
                return (try await backupText(audio, appName: appName, note: note), true)
            }
        case .offline:
            return (try await offlineText(audio, note: note), true)
        case .gemini, .apple:
            if settings.engine == .gemini { Log.write("No Gemini key yet; using Apple on-device engine") }
            return (try await appleTranscribe(audio, words: words), false)
        case .whisperAPI:
            return (try await WhisperAPITranscriber(baseURL: settings.whisperBaseURL, apiKey: settings.whisperKey,
                                                    model: settings.whisperModel, localeID: settings.language,
                                                    prompt: words.joined(separator: ", ")).transcribe(audio), false)
        }
    }

    /// Groq is fast but much weaker on Hinglish, so it's only the backup (see backupText); Gemini comes first.
    private var useGroq: Bool { false }

    private var groq: GroqClient {
        var g = GroqClient(apiKey: settings.whisperKey)
        // Full large-v3: noticeably better with Hindi / Hinglish than turbo, still under a second on Groq.
        g.whisperModel = settings.whisperModel.isEmpty || settings.whisperModel == "whisper-large-v3-turbo" ? "whisper-large-v3" : settings.whisperModel
        return g
    }

    /// Hint for Whisper: write Hinglish in Roman letters, and know the user's words.
    private var whisperHint: String {
        "Haan bhai, main kal office aa raha hoon, meeting 5 baje hai. " + settings.dictionaryWords.joined(separator: ", ")
    }

    /// Fastest path (~1 s): Groq Whisper → Groq cleanup. nil = Groq unavailable (Gemini takes over).
    private func groqText(_ audio: URL, appName: String?, note: Bool) async -> String? {
        let started = Date()
        let raw: String
        do { raw = try await groq.transcribe(audio, prompt: whisperHint) } catch {
            Log.write("Groq unavailable (\(error.localizedDescription)), using Gemini")
            return nil
        }
        guard !raw.isEmpty else { return "" }
        var text: String
        do {
            text = try await groq.clean(raw, style: settings.scriptStyle, appName: appName, dictionary: settings.dictionaryWords,
                                        snippets: settings.snippetPairs, note: note)
        } catch {
            Log.write("Groq cleanup failed (\(error.localizedDescription))")
            var gemini = GeminiClient(apiKey: settings.geminiKey, model: settings.geminiModel)
            gemini.deadline = 5
            text = GeminiClient.allExhausted(primary: settings.geminiModel) ? LocalCleaner.clean(raw) : (try? await gemini.clean(raw, style: settings.scriptStyle, appName: appName, dictionary: settings.dictionaryWords, note: note))
                ?? LocalCleaner.clean(raw)
        }
        Log.write(String(format: "Groq path done in %.2fs", Date().timeIntervalSince(started)))
        return text.isEmpty ? LocalCleaner.clean(raw) : text
    }

    /// When Gemini can't take audio: Whisper (Groq, if a key is set) or the Mac's own recognizer,
    /// then Gemini *text* cleanup (text keeps working when audio doesn't), then a quick local cleanup.
    private func backupText(_ audio: URL, appName: String?, note: Bool) async throws -> String {
        var raw = ""
        if !settings.whisperKey.isEmpty {
            do {
                raw = try await WhisperAPITranscriber(baseURL: settings.whisperBaseURL, apiKey: settings.whisperKey,
                                                      model: settings.whisperModel, localeID: "",
                                                      prompt: settings.dictionaryWords.joined(separator: ", ")).transcribe(audio)
                Log.write("Backup: Whisper transcribed the audio")
            } catch {
                Log.write("Backup Whisper failed: \(error.localizedDescription)")
            }
        }
        if raw.isEmpty { raw = await liveTranscript?.value ?? "" }
        if raw.isEmpty { raw = (try? await appleTranscribe(audio, words: settings.dictionaryWords)) ?? "" }
        guard !raw.isEmpty else { return "" }
        if !settings.geminiKey.isEmpty {
            var gemini = GeminiClient(apiKey: settings.geminiKey, model: settings.geminiModel)
            gemini.deadline = 6
            if let cleaned = try? await gemini.clean(raw, style: settings.scriptStyle, appName: appName,
                                                     dictionary: settings.dictionaryWords, note: note), !cleaned.isEmpty {
                return cleaned
            }
        }
        // Gemini out (e.g. daily free limit): Groq writes it in your style (Polished English / Hinglish).
        if !settings.whisperKey.isEmpty,
           let cleaned = try? await groq.clean(raw, style: settings.scriptStyle, appName: appName, dictionary: settings.dictionaryWords,
                                               snippets: settings.snippetPairs, note: note), !cleaned.isEmpty {
            Log.write("Backup: Groq cleaned the text")
            return cleaned
        }
        return LocalCleaner.clean(raw)
    }

    /// Fully on-device: the live transcript (or a fresh pass over the file) cleaned by Apple Intelligence.
    private func offlineText(_ audio: URL, note: Bool) async throws -> String {
        var raw = await liveTranscript?.value ?? ""
        if raw.isEmpty { raw = try await appleTranscribe(audio, words: settings.dictionaryWords) }
        return await OfflineCleaner.clean(raw, style: settings.scriptStyle, dictionary: settings.dictionaryWords,
                                          snippets: settings.snippetPairs, note: note)
    }

    private func appleTranscribe(_ audio: URL, words: [String]) async throws -> String {
        if await ModernAppleTranscriber.supportedLocale(for: settings.language) != nil {
            return try await ModernAppleTranscriber(localeID: settings.language, contextualStrings: words).transcribe(audio)
        }
        return try await AppleSpeechTranscriber(localeID: settings.language, contextualStrings: words).transcribe(audio)
    }

    private func cleanUp(_ raw: String, appName: String?, note: Bool) async -> String {
        let local = LocalCleaner.clean(raw)
        do {
            switch settings.aiProvider {
            case .gemini where !settings.geminiKey.isEmpty:
                return try await GeminiClient(apiKey: settings.geminiKey, model: settings.geminiModel)
                    .clean(raw, style: settings.scriptStyle, appName: appName, dictionary: settings.dictionaryWords, note: note)
            case .apple:
                return await OfflineCleaner.clean(raw, style: settings.scriptStyle, dictionary: settings.dictionaryWords,
                                                  snippets: settings.snippetPairs, note: note)
            case .claude where !settings.anthropicKey.isEmpty:
                return try await ClaudeCleaner(apiKey: settings.anthropicKey, model: settings.claudeModel)
                    .clean(raw, appName: appName, dictionary: settings.dictionaryWords)
            default:
                return local
            }
        } catch {
            Log.write("AI cleanup failed, using local cleanup: \(error.localizedDescription)")
            return local
        }
    }

    // MARK: - Menus

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        buildMenu(compact: false).items.forEach { item in
            item.menu?.removeItem(item)
            menu.addItem(item)
        }
    }

    private func buildMenu(compact: Bool) -> NSMenu {
        let menu = NSMenu()
        func add(_ title: String, _ action: Selector, _ key: String = "") {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
            item.target = self
            menu.addItem(item)
        }

        if state == .recording {
            add("Stop & transcribe", #selector(stopFromMenu))
            add("Cancel recording", #selector(cancelFromMenu))
        } else {
            add("Start dictation", #selector(startFromMenu))
            add("New voice note", #selector(startVoiceNote))
        }
        add("Paste last dictation", #selector(pasteLast))
        if ReadAloud.shared.isReading {
            add("Stop reading", #selector(stopReadingFromMenu))
        } else {
            let item = NSMenuItem(title: "Read selected text aloud", action: #selector(readSelectionFromMenu), keyEquivalent: "r")
            item.keyEquivalentModifierMask = [.control, .option]
            item.target = self
            menu.addItem(item)
        }
        menu.addItem(.separator())

        let lang = NSMenuItem(title: "Write as: \(settings.scriptStyle.shortTitle)", action: nil, keyEquivalent: "")
        let langMenu = NSMenu()
        for style in ScriptStyle.allCases {
            let item = NSMenuItem(title: style.title, action: #selector(setStyle(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = style.rawValue
            item.state = settings.scriptStyle == style ? .on : .off
            langMenu.addItem(item)
        }
        lang.submenu = langMenu
        menu.addItem(lang)
        add("Open Notes", #selector(openNotes), "n")

        if !compact {
            let recent = NSMenuItem(title: "Recent", action: nil, keyEquivalent: "")
            let sub = NSMenu()
            let items = notes.recentDictations
            if items.isEmpty {
                let empty = NSMenuItem(title: "Nothing yet", action: nil, keyEquivalent: "")
                empty.isEnabled = false
                sub.addItem(empty)
            }
            for note in items {
                let title = note.text.count > 60 ? String(note.text.prefix(60)) + "…" : note.text
                let item = NSMenuItem(title: title, action: #selector(copyText(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = note.text
                item.toolTip = "Click to copy"
                sub.addItem(item)
            }
            recent.submenu = sub
            menu.addItem(recent)
        }

        if !compact {
            let stats = NSMenuItem(title: "Today: \(settings.wordsToday) words · ~\(Settings.minutesSaved(settings.wordsToday)) min saved (total \(settings.wordsTotal))",
                                   action: nil, keyEquivalent: "")
            stats.isEnabled = false
            menu.addItem(.separator())
            menu.addItem(stats)
        }
        add(settings.showBar ? "Hide floating pill" : "Show floating pill", #selector(toggleBar))
        add("Move pill back to bottom center", #selector(resetPill))
        add("Settings…", #selector(openSettingsFromMenu), ",")
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit Hey UC", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        return menu
    }

    @objc private func startFromMenu() { barClicked() }
    @objc private func stopFromMenu() { finishRecording() }
    @objc private func cancelFromMenu() { cancelRecording() }
    @objc private func toggleBar() { settings.showBar.toggle() }
    @objc private func resetPill() { bar.resetPosition() }
    @objc private func openSettingsFromMenu() { openSettings(tab: AXIsProcessTrusted() ? "general" : "setup") }

    /// EN ⇄ HI. [toEnglish] nil = flip. EN means polished English; HI means Hinglish in English letters.
    private func switchMode(toEnglish: Bool?) {
        let english = toEnglish ?? !settings.scriptStyle.isEnglish
        let style: ScriptStyle = english ? (settings.scriptStyle == .english ? .english : .polish)
                                         : (settings.scriptStyle == .devanagari ? .devanagari : .roman)
        guard style != settings.scriptStyle else { return }
        settings.scriptStyle = style
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        Log.write("Writing mode → \(style.shortTitle)")
        switch bar.model.phase {
        case .recording, .handsFree: break // the tag on the pill changes
        default: bar.set(.done("Writing in \(style.shortTitle)"), resetAfter: 1.4)
        }
    }

    @objc private func setStyle(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let style = ScriptStyle(rawValue: raw) else { return }
        settings.scriptStyle = style
        bar.set(.done("Now writing in \(style.shortTitle)"), resetAfter: 1.5)
    }

    @objc private func pasteLast() {
        guard state == .idle, let last = notes.recentDictations.first?.text else { return }
        // Give the menu a moment to close so focus returns to the text box.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            self?.deliver(last, focus: FocusInspector.snapshot(), record: false)
        }
    }

    @objc private func copyText(_ sender: NSMenuItem) {
        guard let text = sender.representedObject as? String else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    // MARK: - Windows

    private func openSettings(tab: String) {
        settings.settingsTab = tab
        if settingsWindow == nil {
            settingsWindow = makeWindow(SettingsView(settings: settings), title: "Hey UC Settings",
                                        style: [.titled, .closable])
        }
        bringToFront(settingsWindow)
    }

    @objc private func openNotes() {
        if notesWindow == nil {
            let view = NotesView(store: notes) { [weak self] in self?.startVoiceNote() }
            notesWindow = makeWindow(view, title: "Hey UC Notes",
                                     style: [.titled, .closable, .resizable, .miniaturizable])
            notesWindow?.setContentSize(NSSize(width: 780, height: 520))
            notesWindow?.center()
        }
        if notes.selection == nil { notes.selection = notes.visible.first?.id }
        bringToFront(notesWindow)
    }

    private func makeWindow<V: View>(_ view: V, title: String, style: NSWindow.StyleMask) -> NSWindow {
        let window = NSWindow(contentViewController: NSHostingController(rootView: view))
        window.title = title
        window.styleMask = style
        window.isReleasedWhenClosed = false
        window.center()
        return window
    }

    private func bringToFront(_ window: NSWindow?) {
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    // MARK: - Helpers

    private func setIcon(recording: Bool) {
        statusItem.button?.image = recording
            ? NSImage(systemSymbolName: "mic.fill", accessibilityDescription: "Hey UC").map { $0.isTemplate = true; return $0 }
            : Self.hMark
    }

    /// The Hey UC mark (an "H" made of sound waves) for the menu bar, drawn to match the app icon.
    private static let hMark: NSImage = {
        let img = NSImage(size: NSSize(width: 18, height: 16), flipped: false) { _ in
            let heights: [CGFloat] = [6.5, 12, 2, 2, 2, 12, 6.5]
            let path = NSBezierPath()
            path.lineWidth = 1.6
            path.lineCapStyle = .round
            for (i, h) in heights.enumerated() {
                let x = 9 + CGFloat(i - 3) * 2.45
                path.move(to: NSPoint(x: x, y: 8 - h / 2)); path.line(to: NSPoint(x: x, y: 8 + h / 2))
            }
            NSColor.black.setStroke(); path.stroke()
            return true
        }
        img.isTemplate = true
        img.accessibilityDescription = "Hey UC"
        return img
    }()

    private func play(_ sound: String) {
        guard settings.sounds else { return }
        NSSound(named: NSSound.Name(sound))?.play()
    }
}
