import AppKit
import ApplicationServices

/// Looks at what has keyboard focus (via the Accessibility API):
/// is it a text box, and is any text selected?
enum FocusInspector {
    struct Snapshot {
        /// true = a text box has focus, false = definitely not, nil = couldn't tell
        var isTextField: Bool?
        var selectedText: String?
    }

    private static let textRoles: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"]

    static func snapshot() -> Snapshot {
        guard AXIsProcessTrusted() else { return Snapshot(isTextField: nil, selectedText: nil) }

        // Chrome and Electron apps (Slack, VS Code, WhatsApp…) only expose their text boxes after this is set.
        if let app = NSWorkspace.shared.frontmostApplication {
            let appElement = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetAttributeValue(appElement, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        }

        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.25)
        var focusedRef: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &focusedRef)
        guard err == .success, let focusedRef, CFGetTypeID(focusedRef) == AXUIElementGetTypeID() else {
            // No focused element at all (e.g. clicked on the desktop) = no text box.
            return Snapshot(isTextField: err == .noValue ? false : nil, selectedText: nil)
        }
        let element = focusedRef as! AXUIElement

        let role = string(element, kAXRoleAttribute) ?? ""
        var settable = DarwinBoolean(false)
        AXUIElementIsAttributeSettable(element, kAXValueAttribute as CFString, &settable)
        let editableFlag = bool(element, "AXEditable") ?? false
        var rangeSettable = DarwinBoolean(false)
        AXUIElementIsAttributeSettable(element, kAXSelectedTextRangeAttribute as CFString, &rangeSettable)

        let isText = textRoles.contains(role) || editableFlag || (settable.boolValue && rangeSettable.boolValue)
        // Web pages report the page itself as focused when no input is active.
        let definitelyNot = ["AXWebArea", "AXWindow", "AXApplication", "AXList", "AXOutline", "AXTable", "AXButton", "AXGroup", "AXScrollArea", "AXImage"].contains(role)

        let selected = string(element, kAXSelectedTextAttribute)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return Snapshot(isTextField: isText ? true : (definitelyNot ? false : nil),
                        selectedText: (selected?.isEmpty ?? true) ? nil : selected)
    }

    private static func string(_ e: AXUIElement, _ attr: String) -> String? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(e, attr as CFString, &v) == .success else { return nil }
        return v as? String
    }

    private static func bool(_ e: AXUIElement, _ attr: String) -> Bool? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(e, attr as CFString, &v) == .success else { return nil }
        return (v as? NSNumber)?.boolValue
    }
}
