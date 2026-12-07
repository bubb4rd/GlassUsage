import Foundation
import Observation
import UserNotifications

/// Decides which notifications a fresh reading earns: one when a window reaches the alert level, and one
/// when a window that alerted resets. `pending` holds the windows that alerted and are waiting for their reset.
enum LimitAlertRules {
    struct Pending: Codable, Equatable {
        /// "Claude session", kept so the reset alert can name a window the provider no longer reports.
        let label: String
        /// The reset the alerted window was heading for; nil when the provider gave none.
        let resetsAt: Date?
        /// Alert threshold that triggered this pending entry; nil for entries saved before threshold tracking.
        var threshold: Double? = nil
    }

    struct Alert: Equatable {
        /// Per window, so a reset alert replaces that window's near-limit alert in Notification Center.
        let id: String
        let title: String
        let body: String
    }

    static func evaluate(_ snapshot: ProviderSnapshot, accountLabel: String? = nil, threshold: Double, now: Date,
                         pending: inout [String: Pending]) -> [Alert] {
        let prefix = snapshot.resolvedAccountID + "/"
        var alerts: [Alert] = []

        // Resets first, so a window whose new period is already past the level can alert again.
        for (key, sent) in pending.sorted(by: { $0.key < $1.key }) where key.hasPrefix(prefix) {
            let window = snapshot.windows.first { prefix + $0.id == key }
            let didReset: Bool
            if let sentReset = sent.resetsAt {
                if sentReset <= now {
                    // Guard against stale backend responses that still return the old reset timestamp and high percent
                    // just after rollover — otherwise each poll would fire both a reset alert and a new near-limit alert.
                    let sameStaleWindow = window.map { $0.percent >= threshold && $0.resetsAt == sentReset } ?? false
                    didReset = !sameStaleWindow
                } else if let window, window.percent < threshold,
                          let newReset = window.resetsAt, newReset.timeIntervalSince(sentReset) > 60 {
                    // Provider rotated to a new window earlier than previously advertised.
                    didReset = true
                } else {
                    didReset = false
                }
            } else {
                // Without a reset time, the window counts as reset once it's back under the level (or gone).
                didReset = window.map { $0.percent < threshold } ?? true
            }
            if didReset {
                pending[key] = nil
                alerts.append(Alert(id: key, title: "\(sent.label) limit reset",
                                    body: "Back to \(Format.percent(window?.percent ?? 0)) used."))
            } else if let priorThreshold = sent.threshold, threshold > priorThreshold {
                // User raised the alert threshold (e.g. 50% -> 90%): clear the lower-threshold record
                // without a spurious reset alert so crossing the higher threshold still notifies.
                pending[key] = nil
            }
        }

        for window in snapshot.windows where window.percent >= threshold {
            let key = prefix + window.id
            guard pending[key] == nil else { continue }
            let label = label(snapshot.provider, accountLabel: accountLabel, window)
            pending[key] = Pending(label: label, resetsAt: window.resetsAt, threshold: threshold)
            let body = window.resetsAt.map { "Resets in \(Format.until($0, now: now)), \(Format.clock($0, now: now))." }
                ?? "Close to the limit."
            alerts.append(Alert(id: key, title: "\(label) at \(Format.percent(window.percent))", body: body))
        }
        return alerts
    }

    /// "Claude session", "Claude (Work) session", "Antigravity Gemini weekly".
    static func label(_ provider: ProviderID, accountLabel: String? = nil, _ window: UsageWindow) -> String {
        let name = accountLabel.map { "\(provider.displayName) (\($0))" } ?? provider.displayName
        return [name, window.group, window.title.lowercased()].compactMap { $0 }.joined(separator: " ")
    }
}

/// Posts limit notifications for each fresh reading. Windows waiting for their reset alert are saved,
/// so a relaunch neither repeats an alert nor loses a reset.
@Observable
final class LimitAlerts: NSObject, UNUserNotificationCenterDelegate {
    /// Notifications for GlassUsage are turned off in System Settings.
    private(set) var isBlocked = false
    /// Called on the main actor when the user clicks a delivered limit notification.
    @ObservationIgnored var onNotificationClick: (@MainActor () -> Void)?

    @ObservationIgnored private let center: UNUserNotificationCenter?
    @ObservationIgnored private var pending: [String: LimitAlertRules.Pending]
    private static let pendingKey = "limitAlertsPending"

    override init() {
        // The notification center needs an app bundle; `swift run` builds go without alerts.
        center = Bundle.main.bundleURL.pathExtension == "app" ? .current() : nil
        pending = UserDefaults.standard.data(forKey: Self.pendingKey)
            .flatMap { try? JSONDecoder().decode([String: LimitAlertRules.Pending].self, from: $0) } ?? [:]
        super.init()
        center?.delegate = self
    }

    /// Asks for permission (macOS prompts only the first time) and notes whether alerts can show.
    func requestPermission() async {
        guard let center else { return }
        let granted = (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false
        isBlocked = !granted
    }

    /// Re-reads the permission, which the user can change in System Settings at any time.
    func refreshPermission() async {
        guard let center else { return }
        isBlocked = await center.notificationSettings().authorizationStatus == .denied
    }

    /// Call with each successful reading of a tracked provider account.
    func check(_ snapshot: ProviderSnapshot, accountLabel: String? = nil, level: LimitAlertLevel, now: Date = .now) {
        guard let threshold = level.threshold else {
            // Turning alerts off forgets what was pending, so turning them on starts fresh.
            if !pending.isEmpty { pending = [:]; save() }
            return
        }
        let alerts = LimitAlertRules.evaluate(snapshot, accountLabel: accountLabel, threshold: threshold, now: now, pending: &pending)
        guard !alerts.isEmpty else { return }
        save()
        for alert in alerts {
            let content = UNMutableNotificationContent()
            content.title = alert.title
            content.body = alert.body
            content.sound = .default
            center?.add(UNNotificationRequest(identifier: alert.id, content: content, trigger: nil), withCompletionHandler: nil)
        }
    }

    /// Drops any pending reset alerts for an account that was removed or disabled.
    func clearPending(accountID: String) {
        let prefix = accountID + "/"
        let keys = pending.keys.filter { $0.hasPrefix(prefix) }
        guard !keys.isEmpty else { return }
        for key in keys { pending[key] = nil }
        save()
    }

    /// Drops pending reset alerts for multiple accounts at once (e.g. when disabling a provider).
    func clearPending(accountIDs: [String]) {
        let prefixes = accountIDs.map { $0 + "/" }
        let keys = pending.keys.filter { key in prefixes.contains { key.hasPrefix($0) } }
        guard !keys.isEmpty else { return }
        for key in keys { pending[key] = nil }
        save()
    }

    private func save() {
        if let data = try? JSONEncoder().encode(pending) {
            UserDefaults.standard.set(data, forKey: Self.pendingKey)
        }
    }

    /// Show alerts as banners even while the panel has GlassUsage in front.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }

    /// Open the GlassUsage panel when the user clicks a limit notification.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            didReceive response: UNNotificationResponse) async {
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier else { return }
        await MainActor.run {
            self.onNotificationClick?()
        }
    }
}
