import AppKit
import ApplicationServices
import ScreenCaptureKit

/// What's on your screen right now, so you can say "ye wala gaana chalao", "neeche scroll karo",
/// "search box mein likho …". Read through Accessibility (the buttons, links and fields of the
/// front window); a picture of the window is added too when Screen Recording is allowed.
enum ScreenContext {
    struct Element {
        let id: Int
        let role: String
        let label: String
        let frame: CGRect
        let ax: AXUIElement
    }

    struct Snapshot {
        let app: String
        let pid: pid_t
        let windowTitle: String
        let windowFrame: CGRect
        let url: String?
        let elements: [Element]
        var image: Data?

        /// The list Gemini reads: "[12] link "Kesariya – Arijit Singh" (x 340, y 520)".
        var promptText: String {
            var s = "Front app: \(app). Window: \"\(windowTitle)\"."
            if let url { s += " Page: \(url)" }
            s += "\nVisible items you can click (positions are inside the window, y grows downwards):\n"
            s += elements.map { e in
                "[\(e.id)] \(e.role) \"\(e.label)\" (x \(Int(e.frame.midX - windowFrame.minX)), y \(Int(e.frame.midY - windowFrame.minY)))"
            }.joined(separator: "\n")
            return s
        }
    }

    private static let wanted: [String: String] = [
        "AXLink": "link", "AXButton": "button", "AXTextField": "text field", "AXTextArea": "text field",
        "AXSearchField": "search field", "AXComboBox": "text field", "AXCheckBox": "checkbox", "AXRadioButton": "option",
        "AXPopUpButton": "menu", "AXMenuButton": "menu", "AXTab": "tab", "AXMenuItem": "menu item",
        "AXHeading": "heading", "AXCell": "item", "AXRow": "row", "AXImage": "image", "AXStaticText": "text"
    ]

    /// Reads the front window. Takes well under a second; gives up early on huge pages.
    static func capture(maxElements: Int = 140, timeBudget: TimeInterval = 0.7) -> Snapshot? {
        guard AXIsProcessTrusted(), let app = NSWorkspace.shared.frontmostApplication,
              app.bundleIdentifier != Bundle.main.bundleIdentifier else { return nil }
        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(axApp, 0.5)
        // Chrome / Electron only expose their page when asked.
        AXUIElementSetAttributeValue(axApp, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(axApp, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)

        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axApp, kAXFocusedWindowAttribute as CFString, &ref) == .success,
              let win = ref else { return nil }
        let window = win as! AXUIElement
        let winFrame = frame(window)
        let visible = winFrame.intersection(NSScreen.screens.map(\.frameInTopLeft).reduce(CGRect.null) { $0.union($1) })

        let start = Date()
        var queue: [(AXUIElement, Int)] = [(window, 0)]
        var head = 0
        var found: [(role: String, label: String, frame: CGRect, ax: AXUIElement)] = []
        var url: String?
        var seenLabels = Set<String>()

        while head < queue.count, head < 6000, Date().timeIntervalSince(start) < timeBudget {
            let (e, depth) = queue[head]
            head += 1
            let role = string(e, kAXRoleAttribute) ?? ""
            if role == "AXWebArea", url == nil, let u = urlValue(e) { url = u }

            let f = frame(e)
            let onScreen = f.width > 2 && f.height > 2 && visible.intersects(f)
            if let kind = wanted[role], onScreen {
                var label = ownLabel(e)
                if label.isEmpty, role != "AXStaticText", role != "AXImage" { label = childText(e) }
                label = String(label.replacingOccurrences(of: "\n", with: " ").prefix(90))
                let key = "\(kind)|\(label)|\(Int(f.midY / 8))"
                if !label.isEmpty || kind.contains("field") {
                    if !seenLabels.contains(key) {
                        seenLabels.insert(key)
                        found.append((kind, label, f, e))
                    }
                }
                // A link/button's own text is already its label: don't list its pieces again.
                if role == "AXLink" || role == "AXButton" { continue }
            }
            // Off-screen containers in web pages can still hold on-screen children (sticky headers), so keep walking
            // but skip things clearly far away.
            if f.height > 0, f.maxY < visible.minY - 3000 || f.minY > visible.maxY + 3000 { continue }
            var kids: CFTypeRef?
            if AXUIElementCopyAttributeValue(e, kAXChildrenAttribute as CFString, &kids) == .success, let arr = kids as? [AXUIElement] {
                queue.append(contentsOf: arr.map { ($0, depth + 1) })
            }
        }

        // Interactive things first, plain text only if there's room; then top-to-bottom order.
        let interactive = found.filter { $0.role != "text" && $0.role != "image" }
        let rest = found.filter { $0.role == "text" || $0.role == "image" }
        let chosen = (interactive + rest).prefix(maxElements)
            .sorted { abs($0.frame.minY - $1.frame.minY) > 6 ? $0.frame.minY < $1.frame.minY : $0.frame.minX < $1.frame.minX }
        let elements = chosen.enumerated().map { Element(id: $0.offset + 1, role: $0.element.role, label: $0.element.label, frame: $0.element.frame, ax: $0.element.ax) }

        Log.write(String(format: "Read the screen: %d items in %.2fs", elements.count, Date().timeIntervalSince(start)))
        return Snapshot(app: app.cleanName ?? "", pid: app.processIdentifier, windowTitle: string(window, kAXTitleAttribute) ?? "",
                        windowFrame: winFrame, url: url, elements: elements, image: nil)
    }

    /// A JPEG of the front window, if Screen Recording permission is on (never asks by itself).
    static func picture(of snap: Snapshot) async -> Data? {
        guard CGPreflightScreenCaptureAccess() else { return nil }
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
            guard let win = content.windows.first(where: {
                $0.owningApplication?.processID == snap.pid && $0.windowLayer == 0 && $0.frame.width > 100
            }) else { return nil }
            let config = SCStreamConfiguration()
            let scale = min(1, 1280 / max(win.frame.width, 1))
            config.width = Int(win.frame.width * scale)
            config.height = Int(win.frame.height * scale)
            config.showsCursor = false
            let cg = try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: win), configuration: config)
            return NSBitmapImageRep(cgImage: cg).representation(using: .jpeg, properties: [.compressionFactor: 0.55])
        } catch {
            Log.write("Screen picture failed: \(error.localizedDescription)")
            return nil
        }
    }

    // MARK: Acting on the screen

    /// Clicks an item from the snapshot: by its number, or else by matching its words.
    static func click(_ target: String, label: String, in snap: Snapshot?) -> String? {
        guard let snap else { return nil }
        var element = Int(target.filter(\.isNumber)).flatMap { id in snap.elements.first { $0.id == id } }
        if element == nil {
            let wantedText = ScreenReader.normalize(label.isEmpty ? target : label)
            guard !wantedText.isEmpty else { return nil }
            element = snap.elements.first { ScreenReader.normalize($0.label) == wantedText }
                ?? snap.elements.first { ScreenReader.normalize($0.label).contains(wantedText) }
        }
        guard let e = element else { return nil }
        NSRunningApplication(processIdentifier: snap.pid)?.activate()
        // Links and buttons: press them directly. Everything else (and if that fails): a real mouse click.
        if ["link", "button", "checkbox", "option", "tab", "menu item", "menu"].contains(e.role),
           AXUIElementPerformAction(e.ax, kAXPressAction as CFString) == .success {
            // Text fields still need focus for typing.
        } else {
            ScreenReader.click(e.frame)
        }
        if e.role.contains("field") {
            AXUIElementSetAttributeValue(e.ax, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        }
        Log.write("Clicked item \(e.id) (\(e.role))")
        return e.label.isEmpty ? e.role : e.label
    }

    /// Scrolls the front window: "down", "up", "top", "bottom"; "little" / "more" changes how far.
    static func scroll(_ direction: String, amount: String, in snap: Snapshot?) {
        let d = direction.lowercased()
        if d == "top" || d == "bottom" {
            _ = MacActions.pressKey(d == "top" ? "home" : "end")
            return
        }
        let a = amount.lowercased()
        let pixels: Int32 = a.contains("little") || a.contains("thoda") ? 250 : a.contains("more") || a.contains("page") || a.contains("zyada") ? 900 : 500
        let sign: Int32 = d.contains("up") ? 1 : -1
        // Scroll goes to the window under the pointer: move it over the front window if it's elsewhere.
        if let f = snap?.windowFrame, f.width > 0 {
            let mouse = CGEvent(source: nil)?.location ?? .zero
            if !f.contains(mouse) { CGWarpMouseCursorPosition(CGPoint(x: f.midX, y: f.midY)) }
        }
        // A few smaller steps look smooth and work in every app.
        for _ in 0..<5 {
            CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: sign * pixels / 5, wheel2: 0, wheel3: 0)?
                .post(tap: .cghidEventTap)
            usleep(16_000)
        }
    }

    /// The address of the page in the front browser window, if it's readable.
    static func frontBrowserURL() -> String? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(axApp, 0.4)
        AXUIElementSetAttributeValue(axApp, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axApp, kAXFocusedWindowAttribute as CFString, &ref) == .success, let w = ref else { return nil }
        var queue = [w as! AXUIElement]
        var head = 0
        while head < queue.count, head < 400 {
            let e = queue[head]; head += 1
            if string(e, kAXRoleAttribute) == "AXWebArea" { return urlValue(e) }
            var kids: CFTypeRef?
            if AXUIElementCopyAttributeValue(e, kAXChildrenAttribute as CFString, &kids) == .success, let arr = kids as? [AXUIElement] {
                queue.append(contentsOf: arr)
            }
        }
        return nil
    }

    // MARK: Helpers

    private static func ownLabel(_ e: AXUIElement) -> String {
        for attr in [kAXTitleAttribute, kAXDescriptionAttribute, "AXLabel", kAXValueAttribute, kAXPlaceholderValueAttribute, kAXHelpAttribute] {
            if let s = string(e, attr)?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty { return s }
        }
        return ""
    }

    /// The words inside a link or button (Chrome often puts them in child text elements).
    private static func childText(_ e: AXUIElement) -> String {
        var parts: [String] = []
        var queue: [(AXUIElement, Int)] = [(e, 0)]
        var head = 0
        while head < queue.count, head < 40, parts.joined().count < 90 {
            let (x, depth) = queue[head]; head += 1
            if depth > 0, let s = string(x, kAXValueAttribute) ?? string(x, kAXTitleAttribute) ?? string(x, kAXDescriptionAttribute) {
                let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
                if !t.isEmpty, !parts.contains(t) { parts.append(t) }
            }
            guard depth < 4 else { continue }
            var kids: CFTypeRef?
            if AXUIElementCopyAttributeValue(x, kAXChildrenAttribute as CFString, &kids) == .success, let arr = kids as? [AXUIElement] {
                queue.append(contentsOf: arr.map { ($0, depth + 1) })
            }
        }
        return parts.joined(separator: " · ")
    }

    private static func urlValue(_ e: AXUIElement) -> String? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(e, "AXURL" as CFString, &v) == .success, let v else { return nil }
        if let u = v as? URL { return u.absoluteString }
        return v as? String
    }

    static func frame(_ e: AXUIElement) -> CGRect {
        var pos = CGPoint.zero, size = CGSize.zero
        var v: CFTypeRef?
        if AXUIElementCopyAttributeValue(e, kAXPositionAttribute as CFString, &v) == .success, let v { AXValueGetValue(v as! AXValue, .cgPoint, &pos) }
        if AXUIElementCopyAttributeValue(e, kAXSizeAttribute as CFString, &v) == .success, let v { AXValueGetValue(v as! AXValue, .cgSize, &size) }
        return CGRect(origin: pos, size: size)
    }

    private static func string(_ e: AXUIElement, _ attr: String) -> String? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(e, attr as CFString, &v) == .success else { return nil }
        return v as? String
    }
}

private extension NSScreen {
    /// The screen's frame in the top-left-origin coordinates Accessibility uses.
    var frameInTopLeft: CGRect {
        let mainHeight = NSScreen.screens.first?.frame.height ?? frame.height
        return CGRect(x: frame.minX, y: mainHeight - frame.maxY, width: frame.width, height: frame.height)
    }
}
