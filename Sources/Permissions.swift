import AppKit
import AVFoundation
import ApplicationServices
import Speech

/// The three macOS permissions Hey UC needs.
enum Permissions {
    struct Status { var accessibility, microphone, speech: Bool }

    static func status() -> Status {
        Status(
            accessibility: AXIsProcessTrusted(),
            microphone: AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
            speech: SFSpeechRecognizer.authorizationStatus() == .authorized
        )
    }

    static func requestAll() {
        requestAccessibility()
        _ = CGRequestPostEventAccess() // lets Hey UC send ⌘V to paste
        AVCaptureDevice.requestAccess(for: .audio) { _ in }
        SFSpeechRecognizer.requestAuthorization { _ in }
    }

    /// Shows the system prompt that sends the user to Privacy & Security → Accessibility.
    static func requestAccessibility() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }

    static func openPane(_ anchor: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") {
            NSWorkspace.shared.open(url)
        }
    }
}
