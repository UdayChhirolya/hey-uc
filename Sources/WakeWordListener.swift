import AVFoundation
import Foundation

/// Listens all the time (on-device, nothing leaves the Mac) for "Hey UC".
/// When it hears it, it records the command that follows until you stop talking,
/// and hands that audio over (including the last few seconds, so "Hey UC Chrome kholo" in one breath works).
final class WakeWordListener {
    var onWake: (() -> Void)?
    /// The command audio (16 kHz WAV), its length, and what Apple's on-device recognizer heard after "Hey UC".
    var onCommand: ((URL, TimeInterval, String) -> Void)?
    private var commandText = ""
    /// Called when "Hey UC" was heard but no command followed.
    var onNoCommand: (() -> Void)?

    private var engine = AVAudioEngine()
    private var startAttempt = 0
    private let transcriber = LiveTranscriber()
    private let fileFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true)!
    private var converter: AVAudioConverter?
    private let lock = NSLock()

    // Shared between the audio thread and the main thread (guarded by `lock`).
    private var ring: [AVAudioPCMBuffer] = []
    private var ringFrames: AVAudioFrameCount = 0
    private var capturing = false
    private var file: AVAudioFile?
    private var fileURL: URL?
    private var framesWritten: AVAudioFramePosition = 0
    private var lastVoice = Date.distantPast
    private var speechAfterWake = false
    private var wakeTime = Date.distantPast
    private var currentLevel: Float = 0
    /// Recent loudness readings, to tell your voice apart from steady background sound (music, fan).
    private var recentDb: [Float] = []

    private var running = false
    private var suspended = false
    private var suspendedAt: Date?
    // Health: when audio last arrived, when the speech engine last produced words, mic device changes.
    private var lastAudio = Date()
    private var lastWords = Date()
    private var engineChanged = false
    private var configObserver: NSObjectProtocol?
    private var watchTimer: Timer?
    private let preRollSeconds: Double = 2.5

    var isRunning: Bool { running }

    // MARK: Start / stop

    /// Apple's echo cancellation: removes what the Mac itself is playing (music, videos) from the mic,
    /// so your voice is still heard while a song plays.
    var echoCancel = false
    /// True while echo cancellation is actually running (then Fn dictation must use `tap`, not its own mic).
    private(set) var echoActive = false
    /// Every mic buffer (mono, cleaned), for Fn dictation while echo cancellation is on. Audio thread.
    var tap: ((AVAudioPCMBuffer) -> Void)?
    private(set) var monoFormat: AVAudioFormat?

    func start(localeID: String) async {
        guard !running else { return }
        startAttempt = 0
        await startEngine(localeID: localeID)
    }

    private func startEngine(localeID: String) async {
        guard !running else { return }
        await transcriber.prepare(localeID: localeID)
        guard transcriber.isReady else { Log.write("Hey UC wake word: speech model not ready"); return }
        transcriber.onUpdate = { [weak self] text in self?.heard(text) }

        let input = engine.inputNode
        if echoCancel {
            do {
                try input.setVoiceProcessingEnabled(true)
                // Don't turn other apps' sound down all the time; Hey UC lowers it itself only while you speak.
                input.voiceProcessingOtherAudioDuckingConfiguration = .init(enableAdvancedDucking: false, duckingLevel: .min)
                Log.write("Echo cancellation on")
            } catch {
                Log.write("Echo cancellation unavailable: \(error.localizedDescription)")
            }
        }
        let micFormat = input.outputFormat(forBus: 0)
        guard micFormat.sampleRate > 0 else { Log.write("Hey UC wake word: no microphone input"); return }
        // With echo cancellation the mic gives several channels; the first one is the cleaned-up voice.
        let monoFormat = AVAudioFormat(standardFormatWithSampleRate: micFormat.sampleRate, channels: 1)!
        self.monoFormat = monoFormat
        converter = AVAudioConverter(from: monoFormat, to: fileFormat)
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 2048, format: micFormat) { [weak self] buffer, _ in
            guard let mono = Self.firstChannel(of: buffer, as: monoFormat) else { return }
            self?.tap?(mono)
            self?.handle(mono)
        }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            Log.write("Hey UC wake word: mic failed: \(error.localizedDescription)")
            input.removeTap(onBus: 0)
            startAttempt += 1
            if startAttempt >= 3, input.isVoiceProcessingEnabled {
                // Echo cancellation keeps failing: listen without it.
                try? input.setVoiceProcessingEnabled(false)
                echoCancel = false
            }
            guard startAttempt <= 6 else {
                Log.write("Hey UC wake word: mic still failing, giving up (say it again after reopening Hey UC)")
                return
            }
            // The mic is often busy for a moment right after switching echo cancellation on/off:
            // start over with a fresh audio engine after a short pause.
            engine = AVAudioEngine()
            try? await Task.sleep(for: .milliseconds(400 * startAttempt))
            Log.write("Hey UC wake word: retrying mic (try \(startAttempt + 1))")
            return await startEngine(localeID: localeID)
        }
        running = true
        lock.withLock { lastAudio = Date() }
        lastWords = Date()
        engineChanged = false
        // Mic switched (AirPods, a phone, a USB device): the engine silently stops. Note it for the watchdog.
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        configObserver = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            Log.write("Hey UC wake word: microphone changed")
            self?.engineChanged = true
        }
        echoActive = input.isVoiceProcessingEnabled
        transcriber.start(contextualStrings: ["Hey UC"])
        Log.write("Listening for “Hey UC”")
    }

    func stop() {
        guard running else { return }
        cancelCapture()
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        if engine.inputNode.isVoiceProcessingEnabled { try? engine.inputNode.setVoiceProcessingEnabled(false) }
        engine = AVAudioEngine() // a clean engine for the next start (after echo cancellation it's often stuck)
        transcriber.cancel()
        running = false
        echoActive = false
    }

    /// While you dictate with Fn, the wake word is ignored.
    func suspend() { suspended = true; suspendedAt = Date() }

    /// Called by the watchdog every few seconds. Fixes a stuck speech session itself;
    /// returns a reason when the whole microphone engine must be restarted.
    func checkHealth() -> String? {
        guard running else { return nil }
        let now = Date()
        let (audioAge, voiceAge, busy) = lock.withLock { (now.timeIntervalSince(lastAudio), now.timeIntervalSince(lastVoice), capturing) }
        if engineChanged { return "the microphone changed" }
        if audioAge > 5 { return "no sound from the microphone for \(Int(audioAge)) s" }
        if suspended, let at = suspendedAt, now.timeIntervalSince(at) > 180 {
            Log.write("Hey UC wake word: was paused too long, listening again")
            resume()
            return nil
        }
        // You've been talking but the speech engine hasn't produced a single word for a while: it's stuck.
        if !suspended, !muted, !busy, voiceAge < 15, now.timeIntervalSince(lastWords) > 90 {
            Log.write("Hey UC wake word: speech engine went quiet, starting a fresh session")
            lastWords = now
            transcriber.start(contextualStrings: ["Hey UC"])
        }
        return nil
    }

    /// "Stay on" mode: no "Hey UC" needed. Speaking itself starts a command (until the user says "bas / ab ja sakte ho").
    var stayAwake = false {
        didSet { lock.withLock { stayAwakeAudio = stayAwake } }
    }
    private var stayAwakeAudio = false // copy for the audio thread
    private var awakeStartPending = false
    /// Words heard before the current command started (so only the new words count).
    private var lastHeardText = ""
    private var baselineWords = 0

    /// While Hey UC itself is speaking: don't listen at all, so its own voice saying "Hey UC" never triggers it.
    var muted = false {
        didSet {
            if oldValue && !muted && running && !suspended { transcriber.start(contextualStrings: ["Hey UC"]) } // forget what it heard itself say
        }
    }

    func resume() {
        suspended = false
        suspendedAt = nil
        lastWords = Date()
        lastHeardText = ""
        if running { transcriber.start(contextualStrings: ["Hey UC"]) } // fresh session, old words forgotten
    }

    var level: Float { lock.withLock { currentLevel } }

    // MARK: Audio thread

    private func handle(_ buffer: AVAudioPCMBuffer) {
        var rms: Float = 0
        if let data = buffer.floatChannelData?[0], buffer.frameLength > 0 {
            var sum: Float = 0
            for i in 0..<Int(buffer.frameLength) { sum += data[i] * data[i] }
            rms = sqrt(sum / Float(buffer.frameLength))
        }
        let db = 20 * log10(max(rms, 0.000_01))
        lock.withLock { lastAudio = Date() }
        let level = max(0, min(1, (db + 50) / 50))

        if !suspended && !muted { transcriber.feed(buffer) }

        guard let small = convert(buffer) else { return }
        lock.withLock {
            currentLevel = level
            // Background level = the quieter 25% of the last ~2 s. Voice must stand clearly above it.
            recentDb.append(db)
            if recentDb.count > 48 { recentDb.removeFirst(recentDb.count - 48) }
            let floor = recentDb.sorted()[recentDb.count / 4]
            let voice = db > max(-46, floor + 6)
            let clearVoice = db > max(-36, floor + 12)
            if stayAwakeAudio, !capturing, clearVoice, !awakeStartPending, !suspended, !muted {
                awakeStartPending = true
                DispatchQueue.main.async { [weak self] in self?.beginAwakeCapture() }
            }
            if capturing {
                try? file?.write(from: small)
                framesWritten += AVAudioFramePosition(small.frameLength)
                if voice {
                    lastVoice = Date()
                    if Date().timeIntervalSince(wakeTime) > 0.6 { speechAfterWake = true }
                }
            } else {
                if voice { lastVoice = Date() }
                ring.append(small)
                ringFrames += small.frameLength
                while ringFrames > AVAudioFrameCount(preRollSeconds * fileFormat.sampleRate), let first = ring.first {
                    ringFrames -= first.frameLength
                    ring.removeFirst()
                }
            }
        }
    }

    private static func firstChannel(of buffer: AVAudioPCMBuffer, as mono: AVAudioFormat) -> AVAudioPCMBuffer? {
        if buffer.format.channelCount == 1 && buffer.format.commonFormat == .pcmFormatFloat32 && !buffer.format.isInterleaved { return buffer }
        guard let src = buffer.floatChannelData, let out = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: buffer.frameLength) else { return nil }
        out.frameLength = buffer.frameLength
        let stride = buffer.format.isInterleaved ? Int(buffer.format.channelCount) : 1
        let dst = out.floatChannelData![0]
        for i in 0..<Int(buffer.frameLength) { dst[i] = src[0][i * stride] }
        return out
    }

    private func convert(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let converter else { return nil }
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * fileFormat.sampleRate / buffer.format.sampleRate) + 32
        guard let out = AVAudioPCMBuffer(pcmFormat: fileFormat, frameCapacity: capacity) else { return nil }
        var fed = false
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            if fed { status.pointee = .noDataNow; return nil }
            fed = true
            status.pointee = .haveData
            return buffer
        }
        return error == nil && out.frameLength > 0 ? out : nil
    }

    // MARK: Wake word

    /// Matches "Hey UC" and the ways a recognizer tends to hear it.
    static func findWake(in text: String) -> Range<String.Index>? {
        let lower = text.lowercased()
        let pattern = #"(\b(hey|hay|hei|hi|he|a|k)[\s,.!-]*(u[\s.-]*c\b|you[\s,.-]*see\b|you[\s,.-]*sea\b|you[\s,.-]*c\b|yu[\s.-]*c\b|u[\s.-]*see\b|yousee\b|ucee\b|uc\b|yusi\b|usee\b|you'?ll[\s,.-]*see\b|lucy\b|luci\b|yu[\s.-]*see\b|you[\s,.-]*si\b|uci\b|u[\s.-]*c[\s.-]*e\b))|\bk[\s.-]*u[\s.-]*c\b|\bkuc\b|\bheyuc\b"#
        return lower.range(of: pattern, options: .regularExpression)
    }

    private func heard(_ text: String) {
        lastWords = Date()
        guard running, !suspended, !muted else { return }
        lastHeardText = text
        if stayAwake, lock.withLock({ capturing }) {
            // No wake phrase in this mode: everything said since the command began is the command.
            let words = text.split(separator: " ")
            commandText = words.dropFirst(min(baselineWords, words.count)).joined(separator: " ")
            return
        }
        if lock.withLock({ capturing }) {
            // Keep what is said after "Hey UC" (used for instant local commands).
            if let r = Self.findWake(in: text) {
                let after = String(text[r.upperBound...])
                // New words = the user is talking, even if the mic level looked quiet (echo cancellation
                // lowers it a lot). Without this, a soft-spoken command was dropped after 6 s.
                if after.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).count >
                    commandText.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).count {
                    lock.withLock { lastVoice = Date(); speechAfterWake = true }
                }
                commandText = after
            }
            return
        }
        guard let range = Self.findWake(in: text) else {
            if text.count > 400 { transcriber.start(contextualStrings: ["Hey UC"]); lastHeardText = "" } // keep the session short
            return
        }
        // Words already said after "Hey UC" (e.g. "Hey UC Chrome kholo" in one breath).
        let after = text.lowercased()[range.upperBound...]
        let wordsAfter = after.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).count
        commandText = String(text[range.upperBound...])
        beginCapture(alreadySpoke: wordsAfter >= 2)
    }

    private func beginAwakeCapture() {
        defer { lock.withLock { awakeStartPending = false } }
        guard stayAwake, running, !suspended, !muted, !lock.withLock({ capturing }) else { return }
        baselineWords = lastHeardText.split(separator: " ").count
        commandText = ""
        beginCapture(alreadySpoke: true)
    }

    private func beginCapture(alreadySpoke: Bool) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("heyuc-cmd-\(UUID().uuidString).wav")
        guard let f = try? AVAudioFile(forWriting: url, settings: fileFormat.settings, commonFormat: .pcmFormatInt16, interleaved: true) else { return }
        lock.withLock {
            file = f
            fileURL = url
            framesWritten = 0
            for b in ring { try? f.write(from: b); framesWritten += AVAudioFramePosition(b.frameLength) }
            ring.removeAll()
            ringFrames = 0
            wakeTime = Date()
            speechAfterWake = alreadySpoke
            capturing = true
        }
        Log.write(stayAwake ? "Listening (stay-on mode)" : "“Hey UC” heard")
        onWake?()

        watchTimer?.invalidate()
        watchTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in self?.checkEnd() }
    }

    /// Ends the command after ~0.75 s without your voice, gives up if nothing is said within 6 s, and caps it at 12 s.
    private func checkEnd() {
        let (sinceWake, sinceVoice, spoke) = lock.withLock {
            (Date().timeIntervalSince(wakeTime), Date().timeIntervalSince(lastVoice), speechAfterWake)
        }
        if spoke && sinceVoice > 0.9 && sinceWake > 0.8 {
            endCapture()
        } else if !spoke && sinceWake > 6 {
            cancelCapture()
            onNoCommand?()
        } else if sinceWake > 12 {
            endCapture()
        }
    }

    /// Finish now (e.g. the user clicked stop on the pill).
    func endCapture() {
        watchTimer?.invalidate()
        watchTimer = nil
        let result: (URL, TimeInterval)? = lock.withLock {
            guard capturing, let url = fileURL else { return nil }
            capturing = false
            file = nil
            fileURL = nil
            return (url, Double(framesWritten) / fileFormat.sampleRate)
        }
        if let (url, duration) = result {
            AudioRecorder.normalize(url)
            let text = commandText.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
            commandText = ""
            lastHeardText = ""
            transcriber.cancel()
            onCommand?(url, duration, text)
        }
    }

    func cancelCapture() {
        watchTimer?.invalidate()
        watchTimer = nil
        let url: URL? = lock.withLock {
            let u = capturing ? fileURL : nil
            capturing = false
            file = nil
            fileURL = nil
            return u
        }
        if let url { try? FileManager.default.removeItem(at: url) }
        commandText = ""
        lastHeardText = ""
        transcriber.cancel()
    }

    var isCapturing: Bool { lock.withLock { capturing } }
}
