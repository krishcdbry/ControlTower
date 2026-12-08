import AppKit
import ServiceManagement
import SwiftUI

/// Shows the preferences in a window of our own.
///
/// `NSApp.sendAction(Selector(("showSettingsWindow:")))` no longer opens the
/// SwiftUI `Settings` scene on macOS 14 and later, which left the Settings menu
/// item and the gear button doing nothing.
@MainActor
final class SettingsWindowController {
    static let shared = SettingsWindowController()

    private var window: NSWindow?

    func show(settings: SettingsStore, usageStore: UsageStore) {
        if self.window == nil {
            let hosting = NSHostingController(
                rootView: PreferencesView(settings: settings, usageStore: usageStore)
            )
            let window = NSWindow(contentViewController: hosting)
            window.title = "Control Tower Settings"
            window.styleMask = [.titled, .closable, .miniaturizable]
            window.isReleasedWhenClosed = false
            window.center()
            self.window = window
        }
        NSApp.activate(ignoringOtherApps: true)
        self.window?.makeKeyAndOrderFront(nil)
    }
}

/// Registers the app as a login item through ServiceManagement.
enum LaunchAtLogin {
    static var isEnabled: Bool {
        SMAppService.mainApp.status == .enabled
    }

    static func apply(_ enabled: Bool) {
        do {
            if enabled {
                if SMAppService.mainApp.status != .enabled {
                    try SMAppService.mainApp.register()
                }
            } else if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            // Fails for a bundle that is not in /Applications or not signed;
            // the switch then reflects the real state on next launch.
            NSLog("Control Tower: launch at login change failed: \(error.localizedDescription)")
        }
    }
}
