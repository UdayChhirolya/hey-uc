import AppKit

/// Watches a single modifier key system-wide and reports press / release.
/// Global key monitoring needs the Accessibility permission.
final class HotkeyMonitor {
    var hotkey: HotkeyChoice = .fn { didSet { isDown = false } }
    /// Bool = Shift was held at the moment of pressing (voice-note mode).
    var onPress: ((Bool) -> Void)?
    var onRelease: (() -> Void)?
    var onEscape: (() -> Void)?
    /// Control + Option + R: read the selected text aloud (again to stop).
    var onReadAloud: (() -> Void)?
    /// Control + Option + E: switch between English and Hinglish writing.
    var onToggleMode: (() -> Void)?

    private var monitors: [Any] = []
    private var isDown = false
    /// True if Control was held at any moment while the hotkey was down (= command mode).
    private(set) var controlUsed = false

    func start() {
        stop()
        // Global monitor: events going to OTHER apps (the normal case).
        if let m = NSEvent.addGlobalMonitorForEvents(matching: [.flagsChanged, .keyDown], handler: { [weak self] e in
            self?.handle(e)
        }) { monitors.append(m) }
        // Local monitor: events going to Hey UC itself (e.g. Settings window is focused).
        if let m = NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged, .keyDown], handler: { [weak self] e in
            self?.handle(e)
            return e
        }) { monitors.append(m) }
    }

    func stop() {
        monitors.forEach { NSEvent.removeMonitor($0) }
        monitors.removeAll()
    }

    private func handle(_ e: NSEvent) {
        if e.type == .keyDown {
            if e.keyCode == 53 { onEscape?() } // kVK_Escape
            let mods = e.modifierFlags.intersection([.control, .option, .command, .shift])
            if e.keyCode == 15, mods == [.control, .option] { onReadAloud?() } // R
            if e.keyCode == 14, mods == [.control, .option] { onToggleMode?() } // E
            return
        }
        if isDown, e.modifierFlags.contains(.control) { controlUsed = true }
        guard e.keyCode == hotkey.keyCode else { return }
        let down = e.modifierFlags.contains(hotkey.flag)
        if down && !isDown {
            isDown = true
            controlUsed = e.modifierFlags.contains(.control)
            onPress?(e.modifierFlags.contains(.shift))
        } else if !down && isDown {
            isDown = false
            onRelease?()
        }
    }
}
