import AppKit

/// Inserts text into whatever app has focus: put it on the clipboard, send ⌘V,
/// then put the user's previous clipboard back. Needs the Accessibility permission.
enum Paster {
    static func paste(_ text: String, restoreClipboard: Bool = true) {
        let pb = NSPasteboard.general

        // Snapshot the current clipboard (all types: text, images, files...).
        let saved: [NSPasteboardItem] = (pb.pasteboardItems ?? []).map { item in
            let copy = NSPasteboardItem()
            for type in item.types {
                if let data = item.data(forType: type) { copy.setData(data, forType: type) }
            }
            return copy
        }

        pb.clearContents()
        pb.setString(text, forType: .string)

        let source = CGEventSource(stateID: .combinedSessionState)
        let vKey: CGKeyCode = 9 // kVK_ANSI_V
        let down = CGEvent(keyboardEventSource: source, virtualKey: vKey, keyDown: true)
        let up = CGEvent(keyboardEventSource: source, virtualKey: vKey, keyDown: false)
        down?.flags = .maskCommand
        up?.flags = .maskCommand
        down?.post(tap: .cghidEventTap)
        up?.post(tap: .cghidEventTap)

        // Give the target app time to read the clipboard before restoring it.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            guard restoreClipboard, !saved.isEmpty else { return }
            pb.clearContents()
            pb.writeObjects(saved)
        }
    }
}
