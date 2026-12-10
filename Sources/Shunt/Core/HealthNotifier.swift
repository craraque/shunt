import Foundation
import UserNotifications

/// macOS notifications for the upstream watchdog. Authorization is requested
/// lazily on the first outage so a healthy install never sees a prompt.
@MainActor
final class HealthNotifier: NSObject, UNUserNotificationCenterDelegate {

    static let downCategory = "UPSTREAM_DOWN"
    static let restartAction = "RESTART_UPSTREAM"
    static let ignoreAction = "IGNORE_OUTAGE"
    private static let downIdentifier = "shunt.upstream.down"
    private static let recoveredIdentifier = "shunt.upstream.recovered"
    private static let tunnelDownIdentifier = "shunt.tunnel.down"
    private static let tunnelBackIdentifier = "shunt.tunnel.back"

    /// Invoked when the user picks a notification action (or clicks the
    /// banner body, which maps to `onOpen`).
    var onRestart: (() -> Void)?
    var onIgnore: (() -> Void)?
    var onOpen: (() -> Void)?

    private var center: UNUserNotificationCenter { .current() }
    private var authorizationRequested = false

    func install() {
        center.delegate = self
        let restart = UNNotificationAction(identifier: Self.restartAction, title: "Restart upstream", options: [])
        let ignore = UNNotificationAction(identifier: Self.ignoreAction, title: "Ignore", options: [])
        let category = UNNotificationCategory(
            identifier: Self.downCategory,
            actions: [restart, ignore],
            intentIdentifiers: [],
            options: []
        )
        center.setNotificationCategories([category])
    }

    func postDown(upstream: String, since: Date, canRestart: Bool) {
        let content = UNMutableNotificationContent()
        content.title = "Upstream not responding"
        content.body = "No answer from \(upstream) since \(Self.timeFormatter.string(from: since)). Routed apps can't reach the network."
        content.sound = .default
        if canRestart {
            content.categoryIdentifier = Self.downCategory
        }
        center.removeDeliveredNotifications(withIdentifiers: [Self.recoveredIdentifier])
        post(identifier: Self.downIdentifier, content: content)
    }

    func postRecovered(downtime: TimeInterval) {
        let content = UNMutableNotificationContent()
        content.title = "Upstream recovered"
        content.body = "Routing is working again (down \(Self.describe(downtime)))."
        center.removeDeliveredNotifications(withIdentifiers: [Self.downIdentifier])
        post(identifier: Self.recoveredIdentifier, content: content)
    }

    // MARK: Tunnel watchdog

    func postTunnelDropped(since: Date) {
        let content = UNMutableNotificationContent()
        content.title = "Shunt tunnel stopped"
        content.body = "Routing went down unexpectedly at \(Self.timeFormatter.string(from: since)). Restarting it now."
        content.sound = .default
        center.removeDeliveredNotifications(withIdentifiers: [Self.tunnelBackIdentifier])
        post(identifier: Self.tunnelDownIdentifier, content: content)
    }

    func postTunnelRecovered(downtime: TimeInterval) {
        let content = UNMutableNotificationContent()
        content.title = "Shunt tunnel restored"
        content.body = "Routing is working again (down \(Self.describe(downtime)))."
        center.removeDeliveredNotifications(withIdentifiers: [Self.tunnelDownIdentifier])
        post(identifier: Self.tunnelBackIdentifier, content: content)
    }

    func postTunnelRestartedBySystem(at: Date) {
        let content = UNMutableNotificationContent()
        content.title = "Shunt tunnel restarted"
        content.body = "The proxy extension stopped unexpectedly and macOS restarted it at \(Self.timeFormatter.string(from: at)). Routing is working."
        center.removeDeliveredNotifications(withIdentifiers: [Self.tunnelDownIdentifier])
        post(identifier: Self.tunnelBackIdentifier, content: content)
    }

    func clearTunnelDown() {
        center.removeDeliveredNotifications(withIdentifiers: [Self.tunnelDownIdentifier])
    }

    func clearDown() {
        center.removeDeliveredNotifications(withIdentifiers: [Self.downIdentifier])
    }

    private func post(identifier: String, content: UNNotificationContent) {
        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
        Task { @MainActor in
            await ensureAuthorized()
            do {
                try await center.add(request)
            } catch {
                Log.error("health notifier: add failed: \(error.localizedDescription)")
            }
        }
    }

    private func ensureAuthorized() async {
        guard !authorizationRequested else { return }
        authorizationRequested = true
        do {
            let granted = try await center.requestAuthorization(options: [.alert, .sound])
            Log.info("health notifier: authorization granted=\(granted)")
        } catch {
            Log.error("health notifier: authorization failed: \(error.localizedDescription)")
        }
    }

    // MARK: UNUserNotificationCenterDelegate

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        // LSUIElement apps are always "foreground"; show the banner anyway.
        [.banner, .sound]
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        let action = response.actionIdentifier
        await MainActor.run {
            switch action {
            case Self.restartAction: self.onRestart?()
            case Self.ignoreAction: self.onIgnore?()
            case UNNotificationDefaultActionIdentifier: self.onOpen?()
            default: break
            }
        }
    }

    // MARK: Formatting

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .none
        f.timeStyle = .short
        return f
    }()

    static func describe(_ interval: TimeInterval) -> String {
        let minutes = Int((interval / 60).rounded())
        if minutes < 1 { return "\(Int(interval)) s" }
        if minutes < 60 { return "\(minutes) min" }
        return "\(minutes / 60) h \(minutes % 60) min"
    }
}
