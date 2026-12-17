import AVFoundation
import Foundation
import Speech

/// Anything that turns an audio file into raw text.
protocol Transcriber {
    func transcribe(_ audio: URL) async throws -> String
}

// MARK: - Apple SpeechAnalyzer + SpeechTranscriber (macOS 26+, on-device, much more accurate)

struct ModernAppleTranscriber: Transcriber {
    let localeID: String
    let contextualStrings: [String]

    /// Returns nil when this Mac / language can't use the modern engine.
    static func supportedLocale(for id: String) async -> Locale? {
        await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: id.isEmpty ? "en-IN" : id))
    }

    func transcribe(_ audio: URL) async throws -> String {
        guard let locale = await Self.supportedLocale(for: localeID) else {
            throw BoloError.message("This language is not supported by Apple's on-device engine.")
        }
        let transcriber = SpeechTranscriber(locale: locale, preset: .transcription)

        // First use of a language downloads Apple's on-device model (handled by macOS).
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            Log.write("Downloading speech model for \(locale.identifier)…")
            try await request.downloadAndInstall()
        }

        let context = AnalysisContext()
        if !contextualStrings.isEmpty { context.contextualStrings[.general] = contextualStrings }

        // Start reading results before feeding audio so nothing is missed.
        let collector = Task { () throws -> String in
            var parts: [String] = []
            for try await result in transcriber.results {
                parts.append(String(result.text.characters))
            }
            return parts.joined()
        }
        let file = try AVAudioFile(forReading: audio)
        let analyzer = try await SpeechAnalyzer(inputAudioFile: file, modules: [transcriber],
                                                analysisContext: context, finishAfterFile: true)
        let text = try await collector.value
        _ = analyzer // keep the analyzer alive until all results arrived
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - Legacy Apple Speech framework (SFSpeechRecognizer), fallback for older setups

final class AppleSpeechTranscriber: Transcriber {
    private let recognizer: SFSpeechRecognizer?
    private let contextualStrings: [String]
    private var task: SFSpeechRecognitionTask?

    init(localeID: String, contextualStrings: [String]) {
        let id = localeID.isEmpty ? "en-IN" : localeID
        self.recognizer = SFSpeechRecognizer(locale: Locale(identifier: id))
        self.contextualStrings = contextualStrings
    }

    func transcribe(_ audio: URL) async throws -> String {
        guard SFSpeechRecognizer.authorizationStatus() == .authorized else {
            throw BoloError.message("Speech Recognition permission is off. Enable it in Settings → Permissions.")
        }
        guard let recognizer, recognizer.isAvailable else {
            throw BoloError.message("Apple speech recognition is not available for this language.")
        }
        let request = SFSpeechURLRecognitionRequest(url: audio)
        request.shouldReportPartialResults = false
        request.addsPunctuation = true
        request.contextualStrings = contextualStrings
        if recognizer.supportsOnDeviceRecognition { request.requiresOnDeviceRecognition = true }

        return try await withCheckedThrowingContinuation { cont in
            var finished = false
            task = recognizer.recognitionTask(with: request) { result, error in
                if finished { return }
                if let error = error as NSError? {
                    finished = true
                    // 1110 = "No speech detected": treat as empty, not as a failure.
                    if error.code == 1110 { cont.resume(returning: "") } else { cont.resume(throwing: error) }
                    return
                }
                if let result, result.isFinal {
                    finished = true
                    cont.resume(returning: result.bestTranscription.formattedString)
                }
            }
        }
    }
}

// MARK: - OpenAI-compatible /audio/transcriptions endpoint (Groq, OpenAI, local servers)

struct WhisperAPITranscriber: Transcriber {
    let baseURL: String
    let apiKey: String
    let model: String
    let localeID: String
    let prompt: String

    func transcribe(_ audio: URL) async throws -> String {
        guard !apiKey.isEmpty else { throw BoloError.message("Add a Whisper API key in Settings → Transcription.") }
        let base = baseURL.hasSuffix("/") ? String(baseURL.dropLast()) : baseURL
        guard let url = URL(string: base + "/audio/transcriptions") else {
            throw BoloError.message("Whisper base URL is not valid.")
        }

        let boundary = "Boundary-\(UUID().uuidString)"
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 60
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")

        var body = Data()
        func field(_ name: String, _ value: String) {
            body.append("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".data(using: .utf8)!)
        }
        field("model", model)
        field("response_format", "json")
        // Whisper wants ISO-639-1 ("en", "hi"); empty = auto-detect (good for Hinglish).
        if let lang = localeID.split(separator: "-").first, !lang.isEmpty { field("language", String(lang)) }
        if !prompt.isEmpty { field("prompt", prompt) }
        body.append("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"audio.wav\"\r\nContent-Type: audio/wav\r\n\r\n".data(using: .utf8)!)
        body.append(try Data(contentsOf: audio))
        body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)

        let (data, resp) = try await URLSession.shared.upload(for: req, from: body)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            let msg = String(data: data, encoding: .utf8) ?? ""
            throw BoloError.message("Whisper API error \(status): \(msg.prefix(200))")
        }
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        return (json?["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
