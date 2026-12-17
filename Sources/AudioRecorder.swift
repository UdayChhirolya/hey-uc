import AVFoundation

/// Records the microphone with AVAudioEngine:
///  - writes a 16 kHz mono 16-bit WAV (the format speech models like best),
///  - reports the loudness for the waveform,
///  - hands every audio buffer to `onBuffer` so the live transcriber can show words while you speak.
final class AudioRecorder {
    /// Called on the audio thread with each microphone buffer (in the mic's own format).
    var onBuffer: ((AVAudioPCMBuffer) -> Void)?

    private let engine = AVAudioEngine()
    private var file: AVAudioFile?
    private var url: URL?
    private var converter: AVAudioConverter?
    private let fileFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true)!
    private var framesWritten: AVAudioFramePosition = 0
    private var currentLevel: Float = 0
    private(set) var isRecording = false
    /// Fed by someone else's mic tap (the "Hey UC" listener) instead of our own engine.
    private var external = false

    /// Records buffers passed to `feed` (same mic, one audio client: needed while echo cancellation is on).
    func startExternal(format: AVAudioFormat) throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("heyuc-\(UUID().uuidString).wav")
        file = try AVAudioFile(forWriting: url, settings: fileFormat.settings, commonFormat: .pcmFormatInt16, interleaved: true)
        self.url = url
        converter = AVAudioConverter(from: format, to: fileFormat)
        framesWritten = 0
        currentLevel = 0
        external = true
        isRecording = true
    }

    func feed(_ buffer: AVAudioPCMBuffer) {
        guard external, isRecording else { return }
        handle(buffer)
    }

    func start() throws {
        guard AVCaptureDevice.authorizationStatus(for: .audio) != .denied else {
            throw BoloError.message("Microphone permission is off. Turn it on in Settings → Setup.")
        }
        let input = engine.inputNode
        let micFormat = input.outputFormat(forBus: 0)
        guard micFormat.sampleRate > 0, micFormat.channelCount > 0 else {
            throw BoloError.message("No microphone found.")
        }

        let url = FileManager.default.temporaryDirectory.appendingPathComponent("heyuc-\(UUID().uuidString).wav")
        file = try AVAudioFile(forWriting: url, settings: fileFormat.settings, commonFormat: .pcmFormatInt16, interleaved: true)
        self.url = url
        converter = AVAudioConverter(from: micFormat, to: fileFormat)
        framesWritten = 0
        currentLevel = 0

        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 2048, format: micFormat) { [weak self] buffer, _ in
            self?.handle(buffer)
        }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            throw BoloError.message("Microphone could not start. Check the Microphone permission.")
        }
        isRecording = true
    }

    private func handle(_ buffer: AVAudioPCMBuffer) {
        // Loudness for the waveform.
        if let data = buffer.floatChannelData?[0], buffer.frameLength > 0 {
            var sum: Float = 0
            for i in 0..<Int(buffer.frameLength) { sum += data[i] * data[i] }
            let rms = sqrt(sum / Float(buffer.frameLength))
            let db = 20 * log10(max(rms, 0.000_01))
            // Normal speaking voice fills the bars; quick rise, gentle fall so they don't flicker.
            let target = max(0, min(1, (db + 52) / 34))
            currentLevel = target > currentLevel ? target : currentLevel * 0.8 + target * 0.2
        }

        onBuffer?(buffer)

        // Down-convert to 16 kHz mono Int16 and append to the WAV.
        guard let converter, let file else { return }
        let ratio = fileFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 32
        guard let out = AVAudioPCMBuffer(pcmFormat: fileFormat, frameCapacity: capacity) else { return }
        var fed = false
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            if fed { status.pointee = .noDataNow; return nil }
            fed = true
            status.pointee = .haveData
            return buffer
        }
        if error == nil, out.frameLength > 0 {
            try? file.write(from: out)
            framesWritten += AVAudioFramePosition(out.frameLength)
        }
    }

    /// Current input loudness, 0...1, for the waveform in the pill.
    func level() -> Float { isRecording ? currentLevel : 0 }

    /// Stops recording and returns the file plus how long it is.
    func stop() -> (url: URL, duration: TimeInterval)? {
        guard isRecording, let url else { return nil }
        if external {
            external = false
        } else {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
        isRecording = false
        file = nil // closes the WAV
        converter = nil
        self.url = nil
        Self.normalize(url)
        return (url, Double(framesWritten) / fileFormat.sampleRate)
    }

    /// Brings a quiet recording up to a normal speech level (EarPods / far mic / echo cancellation can make it
    /// 25 dB too quiet, and then the speech model guesses words). 16-bit mono WAV, rewritten in place.
    static func normalize(_ url: URL) {
        guard let file = try? AVAudioFile(forReading: url, commonFormat: .pcmFormatInt16, interleaved: true),
              file.length > 1600,
              let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)),
              (try? file.read(into: buf)) != nil, let ch = buf.int16ChannelData?[0] else { return }
        let n = Int(buf.frameLength)
        // Peak = the 99.9th percentile, so one click doesn't stop the boost.
        var hist = [Int](repeating: 0, count: 32769)
        for i in 0..<n { hist[Int(abs(Int32(ch[i])))] += 1 }
        var count = 0, peak = 32768
        for v in stride(from: 32768, through: 0, by: -1) { count += hist[v]; if count > n / 1000 { peak = max(v, 1); break } }
        let gain = min(40.0, 0.7 * 32767.0 / Double(peak))
        guard gain > 1.5 else { return }
        for i in 0..<n { ch[i] = Int16(max(-32767, min(32767, Double(ch[i]) * gain))) }
        let settings = file.fileFormat.settings
        guard let out = try? AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatInt16, interleaved: true) else { return }
        try? out.write(from: buf)
        Log.write(String(format: "Quiet mic: boosted the recording ×%.0f", gain))
    }

    func cancel() {
        if let (url, _) = stop() { try? FileManager.default.removeItem(at: url) }
    }
}

enum BoloError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self { case .message(let m): return m }
    }
}
