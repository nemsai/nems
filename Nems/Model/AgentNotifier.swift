import AppKit
import NemsProtocol
import UserNotifications
import os

/// Posts macOS notifications when an agent needs you, finishes or fails. Clicking one
/// opens the agent's tab and pane.
final class AgentNotifier: NSObject {
    static let shared = AgentNotifier()

    private let center = UNUserNotificationCenter.current()
    private let preferences = AppPreferences.shared
    private let logger = Logger(subsystem: "dev.nems", category: "notifications")
    private var hasRequestedAuthorization = false

    /// Opens a pane when its notification is clicked.
    var onOpenPane: ((UUID) -> Void)?

    func start() {
        center.delegate = self
    }

    /// Asks for permission the first time Nems has something to say, not at launch.
    @discardableResult
    func requestAuthorizationIfNeeded() async -> Bool {
        let settings = await center.notificationSettings()
        switch settings.authorizationStatus {
        case .authorized, .provisional:
            return true
        case .notDetermined where !hasRequestedAuthorization:
            hasRequestedAuthorization = true
            return (try? await center.requestAuthorization(options: [.alert, .sound, .badge])) ?? false
        default:
            return false
        }
    }

    /// Reacts to an agent's status change.
    func statusChanged(
        pane: UUID,
        from old: AgentStatus?,
        to new: AgentStatus?,
        location: (workspace: String, tab: String)?,
        isMuted: Bool,
        isOnScreen: Bool
    ) {
        // Once the agent no longer needs you, its "needs you" alert is out of date.
        if old?.state == .blocked, new?.state != .blocked {
            center.removeDeliveredNotifications(withIdentifiers: [identifier(pane, .blocked)])
        }
        guard let new, new.state != old?.state else { return }
        let state = new.state
        guard state == .blocked || state == .error || state == .done else { return }
        guard !preferences.doNotDisturb, !isMuted else { return }
        // No need to tell someone about the pane they are looking at.
        guard !(isOnScreen && NSApp.isActive) else { return }
        // The sound plays on its own (also with notifications off), each kind its own.
        AgentSound.play(state == .done ? preferences.doneSound : preferences.needsYouSound)
        guard preferences.notificationsEnabled, state != .done || preferences.notifiesWhenDone else { return }

        let content = UNMutableNotificationContent()
        switch state {
        case .blocked:
            content.title = "\(new.agent) \(blockedPhrase(new.kind))"
        case .error:
            content.title = "\(new.agent) failed"
        default:
            content.title = "\(new.agent) is done"
        }
        if let location {
            content.subtitle = "\(location.workspace) › \(location.tab)"
        }
        content.body = new.message ?? new.title ?? ""
        content.threadIdentifier = pane.uuidString
        content.userInfo = ["pane": pane.uuidString]
        // No sound here: it was played above, with the one chosen for this kind of alert.

        let request = UNNotificationRequest(identifier: identifier(pane, state), content: content, trigger: nil)
        Task {
            guard await requestAuthorizationIfNeeded() else { return }
            do {
                try await center.add(request)
            } catch {
                logger.error("Could not post notification: \(error.localizedDescription)")
            }
        }
    }

    private func blockedPhrase(_ kind: BlockKind?) -> String {
        switch kind {
        case .permission: "needs your permission"
        case .question: "has a question"
        case .auth: "needs you to sign in"
        case nil: "needs you"
        }
    }

    private func identifier(_ pane: UUID, _ state: AgentState) -> String {
        "\(pane.uuidString).\(state.rawValue)"
    }
}

extension AgentNotifier: UNUserNotificationCenterDelegate {
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        let userInfo = response.notification.request.content.userInfo
        if userInfo["scheduledRun"] != nil {
            let action = response.actionIdentifier
            // Only plain values cross to the main actor.
            let run = userInfo["scheduledRun"] as? String
            let task = userInfo["scheduledTask"] as? String
            await MainActor.run {
                var info: [AnyHashable: Any] = ["scheduledRun": run as Any]
                if let task { info["scheduledTask"] = task }
                ScheduledRunNotifier.shared.respond(action: action, userInfo: info)
            }
            return
        }
        guard let value = userInfo["pane"] as? String,
              let pane = UUID(uuidString: value) else { return }
        await MainActor.run {
            AgentNotifier.shared.onOpenPane?(pane)
        }
    }

    /// Shows banners while Nems is in front too; panes on screen were filtered out already.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .list]
    }
}
