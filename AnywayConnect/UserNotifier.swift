import AppKit
import UserNotifications
// ── Banners ──────────────────────────────────────────────────────────────────
//
// The app's "Connecting…", "Connected" and failure banners. They went through
// NSUserNotification, deprecated since macOS 11, which newer macOS drops without an
// error: a refused connect looked like nothing happened. UNUserNotificationCenter asks
// for permission once, on the first banner, and the choice is the user's in System
// Settings ▸ Notifications from then on. Nothing here is essential: the menu's status
// rows and its "Connect failed" row say the same things.
final class UserNotifier: NSObject, UNUserNotificationCenterDelegate {
    static let shared = UserNotifier()
    /// UNUserNotificationCenter needs a bundle identity and traps without one, so a
    /// scratch harness binary (no .app, no identifier) only logs.
    static var available: Bool {
        Bundle.main.bundleIdentifier != nil && Bundle.main.bundleURL.pathExtension == "app"
    }
    /// At launch, so banners show while Settings or Status is frontmost too; by default
    /// the system hides a frontmost app's own notifications.
    func start() {
        guard Self.available else { return }
        UNUserNotificationCenter.current().delegate = self
    }
    /// System Settings ▸ Notifications, opened at this app's page.
    static func openSystemSettings() {
        let id = Bundle.main.bundleIdentifier ?? ""
        let urls = ["x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=\(id)",
                    "x-apple.systempreferences:com.apple.Notifications-Settings.extension"]
        for u in urls {
            if let url = URL(string: u), NSWorkspace.shared.open(url) { return }
        }
    }
    func post(_ text: String) {
        guard Self.available else { NSLog("AnywayConnect: notification: %@", text); return }
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            switch settings.authorizationStatus {
            case .notDetermined:
                // The first banner asks; it is shown if the answer is yes.
                center.requestAuthorization(options: [.alert]) { granted, error in
                    if let error { NSLog("AnywayConnect: notification permission: %@", error.localizedDescription) }
                    if granted { Self.deliver(text, center) }
                }
            case .authorized, .provisional, .ephemeral:
                Self.deliver(text, center)
            case .denied:
                break
            @unknown default:
                Self.deliver(text, center)
            }
        }
    }
    private static func deliver(_ text: String, _ center: UNUserNotificationCenter) {
        let content = UNMutableNotificationContent()
        content.title = "AnywayConnect"
        content.body = text
        // Grouped in Notification Centre; each banner kept in the history.
        content.threadIdentifier = "connection"
        center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)) { error in
            if let error { NSLog("AnywayConnect: notification not shown: %@", error.localizedDescription) }
        }
    }
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list])
    }
}
