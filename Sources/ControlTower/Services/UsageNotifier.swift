import AppKit
import ControlTowerCore
import UserNotifications

/// Posts usage alerts and the weekly summary as macOS notifications.
///
/// Focus (Do Not Disturb) and per-app settings in System Settings decide
/// whether and how they are shown; the app does not override them.
@MainActor
final class UsageNotifier: NSObject, UNUserNotificationCenterDelegate {
    static let shared = UsageNotifier()

    /// Opens the popover when the user clicks a notification.
    var onOpen: (() -> Void)?

    func start() {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        Task {
            _ = try? await center.requestAuthorization(options: [.alert, .sound])
        }
    }

    func deliver(_ alerts: [UsageAlert], now: Date = Date()) {
        for alert in alerts {
            self.post(id: alert.identifier, title: alert.title, body: alert.body(now: now))
        }
    }

    func post(id: String, title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        content.threadIdentifier = "usage"
        let request = UNNotificationRequest(identifier: id, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { error in
            if let error {
                NSLog("Control Tower: notification failed: \(error.localizedDescription)")
            }
        }
    }

    /// Whether macOS currently lets Control Tower show notifications.
    func isAllowed() async -> Bool {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        switch settings.authorizationStatus {
        case .authorized, .provisional:
            return true
        case .notDetermined:
            return (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])) ?? false
        default:
            return false
        }
    }

    /// Sends a sample alert; returns false when notifications are turned off.
    func sendTest() async -> Bool {
        guard await self.isAllowed() else { return false }
        self.post(
            id: "test",
            title: "Control Tower alerts are on",
            body: "You'll be told at 80, 90 and 95% of a limit, when it's used up, and when it resets."
        )
        return true
    }

    static func openSystemSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - UNUserNotificationCenterDelegate

    /// Show alerts even while the popover makes the app active.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .sound, .list]
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        await MainActor.run {
            self.onOpen?()
        }
    }
}
