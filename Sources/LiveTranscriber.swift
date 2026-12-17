import AVFoundation
import Foundation
import FoundationModels
import Speech

/// Apple's on-device speech engine, fed straight from the microphone.
/// Shows words while you speak, and its final transcript powers the offline engine.
final class LiveTranscriber {
    /// Called on the main thread with the transcript so far.
    var onUpdate: ((String) -> Void)?

    private var locale: Locale?
    private var analyzerFormat: AVAudioFormat?
    private var ready = false

    private var transcriber: SpeechTranscriber?
    private var analyzer: SpeechAnalyzer?
    private var continuation: AsyncStream<AnalyzerInput>.Continuation?
    private var resultsTask: Task<Void, Never>?
    private var analyzeTask: Task<Void, Never>?
    private var converter: AVAudioConverter?
    private let lock = NSLock()
    private var finalText = ""
    private var volatileText = ""

    /// Loads the language model once (and asks macOS to download it the first time).
    func prepare(localeID: String) async {
        ready = false
        guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: localeID.isEmpty ? "en-IN" : localeID)) else {
            Log.write("Live text: \(localeID) not supported on this Mac")
            return
        }
        let probe = SpeechTranscriber(locale: locale, preset: .progressiveTranscription)
        do {
            if let request = try await AssetInventory.assetInstallationRequest(supporting: [probe]) {
                Log.write("Live text: downloading Apple speech model for \(locale.identifier)…")
                try await request.downloadAndInstall()
            }
        } catch {
            Log.write("Live text: model download failed: \(error.localizedDescription)")
            return
        }
        self.locale = locale
        analyzerFormat = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [probe])
        ready = analyzerFormat != nil
        Log.write("Live text ready (\(locale.identifier))")
    }

    var isReady: Bool { ready }

    /// Starts a new session. Audio arriving before the analyzer is up is queued, so nothing is lost.
    func start(contextualStrings: [String]) {
        guard ready, let locale, let analyzerFormat else { return }
        cancel()
        lock.lock(); finalText = ""; volatileText = ""; lock.unlock()

        let transcriber = SpeechTranscriber(locale: locale, preset: .progressiveTranscription)
        let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream()
        self.transcriber = transcriber
        self.continuation = continuation
        converter = nil

        resultsTask = Task { [weak self] in
            do {
                for try await result in transcriber.results {
                    guard let self else { return }
                    let text = String(result.text.characters)
                    let all = self.lock.withLock {
                        if result.isFinal { self.finalText += text; self.volatileText = "" } else { self.volatileText = text }
                        return (self.finalText + self.volatileText).trimmingCharacters(in: .whitespaces)
                    }
                    await MainActor.run { self.onUpdate?(all) }
                }
            } catch {
                Log.write("Live text error: \(error.localizedDescription)")
            }
        }

        let analyzer = SpeechAnalyzer(modules: [transcriber])
        self.analyzer = analyzer
        analyzeTask = Task {
            do {
                if !contextualStrings.isEmpty {
                    let context = AnalysisContext()
                    context.contextualStrings[.general] = contextualStrings
                    try await analyzer.setContext(context)
                }
                _ = try await analyzer.analyzeSequence(stream) // runs until the stream is finished
            } catch {
                Log.write("Live text could not start: \(error.localizedDescription)")
            }
        }
    }

    /// Called from the audio thread with each microphone buffer.
    func feed(_ buffer: AVAudioPCMBuffer) {
        guard let continuation, let target = analyzerFormat else { return }
        if buffer.format == target {
            continuation.yield(AnalyzerInput(buffer: buffer))
            return
        }
        if converter == nil || converter?.inputFormat != buffer.format {
            converter = AVAudioConverter(from: buffer.format, to: target)
        }
        guard let converter else { return }
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * target.sampleRate / buffer.format.sampleRate) + 32
        guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return }
        var fed = false
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            if fed { status.pointee = .noDataNow; return nil }
            fed = true
            status.pointee = .haveData
            return buffer
        }
        if error == nil, out.frameLength > 0 { continuation.yield(AnalyzerInput(buffer: out)) }
    }

    /// Stops listening and returns the full transcript.
    func finish() async -> String {
        guard let analyzer, let continuation else { return "" }
        continuation.finish()
        self.continuation = nil
        await analyzeTask?.value
        analyzeTask = nil
        do { try await analyzer.finalizeAndFinishThroughEndOfInput() } catch {
            Log.write("Live text finalize: \(error.localizedDescription)")
        }
        // Wait (briefly) for the last results to arrive.
        let task = resultsTask
        _ = await withTaskGroup(of: Void.self) { group in
            group.addTask { await task?.value }
            group.addTask { try? await Task.sleep(for: .seconds(1.5)) }
            await group.next()
            group.cancelAll()
        }
        self.analyzer = nil
        return lock.withLock { (finalText + volatileText).trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    func cancel() {
        continuation?.finish()
        continuation = nil
        resultsTask?.cancel()
        resultsTask = nil
        if let analyzer { Task { await analyzer.cancelAndFinishNow() } }
        analyzer = nil
    }
}

// MARK: - Offline cleanup with Apple's on-device language model

/// Cleans up raw on-device transcripts with Apple Intelligence (no internet needed).
enum OfflineCleaner {
    static var isAvailable: Bool {
        if case .available = SystemLanguageModel.default.availability { return true }
        return false
    }

    static func clean(_ raw: String, style: ScriptStyle, dictionary: [String], snippets: [(trigger: String, text: String)],
                      note: Bool) async -> String {
        let fallback = LocalCleaner.clean(raw)
        guard isAvailable, !raw.isEmpty else { return fallback }

        var inst = """
        You rewrite raw speech-recognizer output into the final text the speaker wanted to type. Output only that text.
        Rules:
        1. Delete filler words: um, uh, matlab, toh, like, basically, you know.
        2. Self-corrections: if the speaker says X and then "are nahi nahi", "nahi", "matlab nahi", "sorry", "no wait", "actually", "I mean" followed by Y, delete X and the correction words and keep only Y.
        3. Add punctuation and capital letters. Fix words that were obviously misheard.
        4. When the speaker counts points ("point number one", "first", "pehla"), write a numbered list, one "1. " line per point, without the words "point number".
        5. "new line" means a line break, "new paragraph" means a blank line. Never write those words.
        6. \(style.instruction) Do not add anything new.
        Examples:
        input: rent ke liye um assi hazaar bhejne hain are nahi nahi tees hazaar bhejne hain
        output: Rent ke liye 30,000 bhejne hain.
        input: meeting monday ko hai sorry tuesday ko hai
        output: Meeting Tuesday ko hai.
        input: let's meet at five no wait six pm
        output: Let's meet at 6 pm.
        input: points hain point number one demo dikhana hai point number two budget final karna hai
        output: Points hain:
        1. Demo dikhana hai.
        2. Budget final karna hai.
        """
        if !dictionary.isEmpty { inst += "\nSpell these exactly: \(dictionary.joined(separator: ", "))." }
        if !snippets.isEmpty {
            inst += "\nVoice shortcuts (replace the trigger with the text): " + snippets.map { "\"\($0.trigger)\" → \($0.text)" }.joined(separator: "; ")
        }
        if note { inst += "\nThis is a personal note: start with a short title line, then the content as points." }

        do {
            let session = LanguageModelSession(instructions: inst)
            let response = try await session.respond(to: "input: \(raw)\noutput:")
            let text = response.content.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? fallback : text
        } catch {
            Log.write("Apple on-device AI failed: \(error.localizedDescription)")
            return fallback
        }
    }
}
