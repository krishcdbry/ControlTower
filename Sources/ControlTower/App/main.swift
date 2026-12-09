import AppKit

// Plain AppKit entry point. A menu bar app has no main window; the SwiftUI App
// lifecycle reopened the Settings window at every launch and quit the whole
// app, menu bar icon included, when that window was closed.
MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    withExtendedLifetime(delegate) {
        app.run()
    }
}
