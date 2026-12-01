import Foundation
import Observation
import OSLog
import UserNotifications

/// Deep-link target carried in local notification payloads and custom URLs (`<scheme>://schedule?...`).
struct NotificationRoute: Equatable, Sendable {
    enum Action: String, Sendable {
        case openResult = "open"
        case runDue = "run"
    }

    var assistantID: UUID
    var conversationID: UUID?
    var scheduleID: UUID?
    var messageID: UUID?
    var appShortID: String?
    var action: Action

    init(
        assistantID: UUID,
        conversationID: UUID? = nil,
        scheduleID: UUID? = nil,
        messageID: UUID? = nil,
        appShortID: String? = nil,
        action: Action = .openResult
    ) {
        self.assistantID = assistantID
        self.conversationID = conversationID
        self.scheduleID = scheduleID
        self.messageID = messageID
        self.appShortID = appShortID
        self.action = action
    }

    var userInfo: [String: String] {
        var info: [String: String] = [
            "jarvis_route": "1",
            "assistantID": assistantID.uuidString,
            "action": action.rawValue,
        ]
        if let conversationID { info["conversationID"] = conversationID.uuidString }
        if let scheduleID { info["scheduleID"] = scheduleID.uuidString }
        if let messageID { info["messageID"] = messageID.uuidString }
        if let appShortID, !appShortID.isEmpty { info["appShortID"] = appShortID }
        return info
    }

    init?(userInfo: [AnyHashable: Any]) {
        guard let assistantRaw = userInfo["assistantID"] as? String,
              let assistantID = UUID(uuidString: assistantRaw) else { return nil }
        self.assistantID = assistantID
        self.conversationID = (userInfo["conversationID"] as? String).flatMap(UUID.init(uuidString:))
        self.scheduleID = (userInfo["scheduleID"] as? String).flatMap(UUID.init(uuidString:))
        self.messageID = (userInfo["messageID"] as? String).flatMap(UUID.init(uuidString:))
        let appRaw = (userInfo["appShortID"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.appShortID = (appRaw?.isEmpty == false) ? appRaw : nil
        self.action = (userInfo["action"] as? String).flatMap(Action.init(rawValue:)) ?? .openResult
    }

    var deepLinkURL: URL? {
        var comps = URLComponents()
        comps.scheme = ShareInbox.urlScheme
        comps.host = "schedule"
        var items = [
            URLQueryItem(name: "assistant", value: assistantID.uuidString),
            URLQueryItem(name: "action", value: action.rawValue),
        ]
        if let conversationID { items.append(URLQueryItem(name: "conversation", value: conversationID.uuidString)) }
        if let scheduleID { items.append(URLQueryItem(name: "schedule", value: scheduleID.uuidString)) }
        if let messageID { items.append(URLQueryItem(name: "message", value: messageID.uuidString)) }
        if let appShortID, !appShortID.isEmpty { items.append(URLQueryItem(name: "app", value: appShortID)) }
        comps.queryItems = items
        return comps.url
    }

    init?(url: URL) {
        guard url.host() == "schedule" || url.host() == "chat",
              let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let items = comps.queryItems else { return nil }
        func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
        guard let assistantRaw = value("assistant"), let assistantID = UUID(uuidString: assistantRaw) else { return nil }
        self.assistantID = assistantID
        self.conversationID = value("conversation").flatMap(UUID.init(uuidString:))
        self.scheduleID = value("schedule").flatMap(UUID.init(uuidString:))
        self.messageID = value("message").flatMap(UUID.init(uuidString:))
        let appRaw = value("app")?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.appShortID = (appRaw?.isEmpty == false) ? appRaw : nil
        self.action = value("action").flatMap(Action.init(rawValue:)) ?? .openResult
    }
}

/// Manages `UNUserNotificationCenter` permissions, local result notifications, exact-time fallback
/// reminders for scheduled tasks, and deep-link routing when the user taps a notification.
@MainActor
@Observable
final class NotificationService: NSObject {
    static let shared = NotificationService()

    private(set) var authorizationStatus: UNAuthorizationStatus = .notDetermined
    /// Route captured from a notification tap before the UI finished bootstrapping.
    private(set) var pendingRoute: NotificationRoute?

    /// Called when the user taps a notification (foreground, background, or cold launch).
    @ObservationIgnored var onRoute: ((NotificationRoute) -> Void)?
    /// Returns the conversation currently visible on screen, so foreground banners aren't duplicated
    /// while the user is already watching that chat.
    @ObservationIgnored var activeVisibleConversationID: (() -> UUID?)?

    @ObservationIgnored private let center = UNUserNotificationCenter.current()
    @ObservationIgnored private let log = Logger(subsystem: "app.jarvis", category: "Notifications")
    @ObservationIgnored private static let fallbackPrefix = "jarvis.schedule.fallback."
    /// Grace window after `nextRunAt` before firing the fallback tap-to-run notification, giving
    /// iOS `BGAppRefreshTask` a chance to finish first and replace it with the actual fetched summary.
    @ObservationIgnored static let fallbackGraceSeconds: TimeInterval = 120

    private override init() {
        super.init()
    }

    func installDelegate() {
        center.delegate = self
        Task { await refreshAuthorizationStatus() }
    }

    func refreshAuthorizationStatus() async {
        let settings = await center.notificationSettings()
        authorizationStatus = settings.authorizationStatus
    }

    var isAuthorized: Bool {
        authorizationStatus == .authorized || authorizationStatus == .provisional || authorizationStatus == .ephemeral
    }

    @discardableResult
    func requestAuthorizationIfNeeded() async -> Bool {
        #if DEBUG
        if SelfTest.isRequested { return false }
        #endif
        await refreshAuthorizationStatus()
        if isAuthorized { return true }
        if authorizationStatus == .denied { return false }
        do {
            let granted = try await center.requestAuthorization(options: [.alert, .sound, .badge])
            await refreshAuthorizationStatus()
            return granted
        } catch {
            log.error("Notification authorization failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    func consumePendingRoute() -> NotificationRoute? {
        defer { pendingRoute = nil }
        return pendingRoute
    }

    // MARK: Result notifications

    /// Posts an immediate local notification with the agent's fetched update and deep link back to the chat.
    func postResultNotification(
        title: String,
        subtitle: String? = nil,
        body: String,
        route: NotificationRoute
    ) async {
        await refreshAuthorizationStatus()
        guard isAuthorized else { return }

        let content = UNMutableNotificationContent()
        content.title = title
        if let subtitle, !subtitle.isEmpty { content.subtitle = subtitle }
        content.body = Self.notificationPreview(from: body)
        content.sound = .default
        content.threadIdentifier = "assistant-\(route.assistantID.uuidString)"
        content.interruptionLevel = .active
        content.userInfo = route.userInfo

        let request = UNNotificationRequest(
            identifier: "jarvis.result.\(UUID().uuidString)",
            content: content,
            trigger: nil
        )
        do {
            try await center.add(request)
        } catch {
            log.error("Failed to post result notification: \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: Fallback scheduled reminders

    /// Registers up to 3 upcoming fallback notifications per enabled schedule. If iOS wakes the app
    /// via `BGTaskScheduler` and completes the check first, `cancelFallback` clears that occurrence
    /// and posts the real result notification instead; otherwise the user still gets notified on time
    /// and tapping it opens straight to the assistant and runs the due task.
    func syncFallbackReminders(schedules: [ScheduledTask], assistantNames: [UUID: String]) async {
        let pending = await center.pendingNotificationRequests()
        let oldIDs = pending.map(\.identifier).filter { $0.hasPrefix(Self.fallbackPrefix) }
        if !oldIDs.isEmpty {
            center.removePendingNotificationRequests(withIdentifiers: oldIDs)
        }

        await refreshAuthorizationStatus()
        guard isAuthorized else { return }

        let enabled = schedules.filter { $0.enabled && $0.notifyOnComplete }
        guard !enabled.isEmpty else { return }

        // Keep comfortably under iOS's 64 pending local notification limit.
        let perScheduleCap = max(1, min(3, 48 / max(1, enabled.count)))
        let now = Date()
        let calendar = Calendar.current

        for schedule in enabled {
            let assistantName = assistantNames[schedule.assistantID] ?? "Jarvis"
            let occurrences = schedule.upcomingOccurrences(count: perScheduleCap, from: now, calendar: calendar)
            for fireBase in occurrences {
                let fireDate = fireBase.addingTimeInterval(Self.fallbackGraceSeconds)
                guard fireDate > now.addingTimeInterval(5) else { continue }
                let identifier = Self.fallbackIdentifier(scheduleID: schedule.id, occurrence: fireBase)
                let content = UNMutableNotificationContent()
                content.title = schedule.title
                content.subtitle = assistantName
                content.body = "Scheduled check is ready — tap to open \(assistantName) and fetch your update."
                content.sound = .default
                content.threadIdentifier = "assistant-\(schedule.assistantID.uuidString)"
                content.interruptionLevel = .active
                content.userInfo = NotificationRoute(
                    assistantID: schedule.assistantID,
                    conversationID: schedule.conversationID,
                    scheduleID: schedule.id,
                    action: .runDue
                ).userInfo

                let comps = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: fireDate)
                let trigger = UNCalendarNotificationTrigger(dateMatching: comps, repeats: false)
                let request = UNNotificationRequest(identifier: identifier, content: content, trigger: trigger)
                try? await center.add(request)
            }
        }
    }

    /// Cancels any pending or delivered fallback reminder for a schedule whose run just completed.
    func clearFallbackNotifications(for scheduleID: UUID, occurrence: Date? = nil) async {
        let prefix = "\(Self.fallbackPrefix)\(scheduleID.uuidString)."
        let pending = await center.pendingNotificationRequests()
        let matchingPending = pending.map(\.identifier).filter { id in
            guard id.hasPrefix(prefix) else { return false }
            if let occurrence { return id == Self.fallbackIdentifier(scheduleID: scheduleID, occurrence: occurrence) }
            return true
        }
        if !matchingPending.isEmpty {
            center.removePendingNotificationRequests(withIdentifiers: matchingPending)
        }
        let delivered = await center.deliveredNotifications()
        let matchingDelivered = delivered.map(\.request.identifier).filter { $0.hasPrefix(prefix) }
        if !matchingDelivered.isEmpty {
            center.removeDeliveredNotifications(withIdentifiers: matchingDelivered)
        }
    }

    private static func fallbackIdentifier(scheduleID: UUID, occurrence: Date) -> String {
        let stamp = Int(occurrence.timeIntervalSince1970 / 60)
        return "\(fallbackPrefix)\(scheduleID.uuidString).\(stamp)"
    }

    /// Strips markdown formatting so lock-screen notification previews read cleanly.
    static func notificationPreview(from text: String, maxLength: Int = 220) -> String {
        var plain = text
            .replacingOccurrences(of: #"```[\s\S]*?```"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"!\[[^\]]*\]\([^)]*\)"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\[([^\]]+)\]\([^)]*\)"#, with: "$1", options: .regularExpression)
            .replacingOccurrences(of: #"(?m)^#{1,6}\s*"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: "**", with: "")
            .replacingOccurrences(of: "__", with: "")
            .replacingOccurrences(of: "`", with: "")
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if plain.isEmpty { plain = "Your update is ready — tap to view." }
        if plain.count > maxLength {
            plain = String(plain.prefix(maxLength - 1)).trimmingCharacters(in: .whitespaces) + "…"
        }
        return plain
    }
}

extension NotificationService: UNUserNotificationCenterDelegate {
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        let userInfo = notification.request.content.userInfo
        let route = NotificationRoute(userInfo: userInfo)
        let shouldShow = await MainActor.run { () -> Bool in
            guard let route else { return true }
            // Suppress duplicate banner if the user is already watching this exact conversation live.
            if route.action == .openResult,
               let visible = self.activeVisibleConversationID?(),
               visible == route.conversationID {
                return false
            }
            return true
        }
        return shouldShow ? [.banner, .list, .sound] : []
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier else { return }
        let userInfo = response.notification.request.content.userInfo
        guard let route = NotificationRoute(userInfo: userInfo) else { return }
        await MainActor.run {
            if let onRoute = self.onRoute {
                onRoute(route)
            } else {
                self.pendingRoute = route
            }
        }
    }
}
