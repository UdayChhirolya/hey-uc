import AppKit

// Entry point. Hey UC is a menu-bar ("accessory") app: no Dock icon, no main window.
let app = NSApplication.shared
let delegate = MainActor.assumeIsolated { AppDelegate() }
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
