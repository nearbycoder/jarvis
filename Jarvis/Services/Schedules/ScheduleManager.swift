import BackgroundTasks
import Foundation
import Observation
import OSLog
import SwiftData
import UIKit

/// Runs on-device scheduled tasks for assistants via:
/// 1. Exact foreground timer while Jarvis is open,
/// 2. iOS `BGAppRefreshTask` / `BGProcessingTask` while backgrounded, and
/// 3. Exact-time fallback local notifications (`NotificationService`) that deep-link straight back
///    to the assistant and run the check on tap if iOS deferred background execution.
@MainActor
@Observable
final class ScheduleManager {
    static let shared = ScheduleManager()

    /// IDs of schedules currently executing a worker run.
    private(set) var runningScheduleIDs: Set<UUID> = []

    /// Notified whenever schedules are added, edited, deleted or finish a run so the live
    /// `<scheduled_tasks>` prompt section stays current.
    @ObservationIgnored var onSchedulesChanged: (() -> Void)?

    @ObservationIgnored private var registeredBGTasks = false
    @ObservationIgnored private var foregroundTimer: Task<Void, Never>?
    @ObservationIgnored private weak var boundApp: AppModel?
    @ObservationIgnored private var boundContainer: ModelContainer?
    @ObservationIgnored private let log = Logger(subsystem: "app.jarvis", category: "Schedules")

    static var refreshTaskIdentifier: String {
        "\(Bundle.main.bundleIdentifier ?? "com.example.jarvis").schedule.refresh"
    }

    static var processingTaskIdentifier: String {
        "\(Bundle.main.bundleIdentifier ?? "com.example.jarvis").schedule.run"
    }

    // MARK: Lifecycle & BGTaskScheduler registration

    /// Binds `AppModel` + `ModelContainer` so background launches and notification taps can access SwiftData.
    func bind(app: AppModel, container: ModelContainer) {
        boundApp = app
        boundContainer = container
        NotificationService.shared.onRoute = { [weak self, weak app] route in
            guard let self, let app else { return }
            self.handleNotificationRoute(route, app: app, context: container.mainContext)
        }
        NotificationService.shared.activeVisibleConversationID = { [weak app] in
            guard UIApplication.shared.applicationState == .active else { return nil }
            return app?.activeConversation?.conversation.id
        }
        if let pending = NotificationService.shared.consumePendingRoute() {
            handleNotificationRoute(pending, app: app, context: container.mainContext)
        }
    }

    /// Registers `BGTaskScheduler` handlers. Must be called during app launch (`didFinishLaunchingWithOptions`).
    func registerBackgroundTasks() {
        guard !registeredBGTasks else { return }
        registeredBGTasks = true

        BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.refreshTaskIdentifier, using: nil) { task in
            guard let refresh = task as? BGAppRefreshTask else {
                task.setTaskCompleted(success: false)
                return
            }
            Task { @MainActor in
                await self.handleBGTask(refresh)
            }
        }
        BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.processingTaskIdentifier, using: nil) { task in
            guard let processing = task as? BGProcessingTask else {
                task.setTaskCompleted(success: false)
                return
            }
            Task { @MainActor in
                await self.handleBGTask(processing)
            }
        }
        log.info("Registered BGTaskScheduler identifiers: \(Self.refreshTaskIdentifier, privacy: .public), \(Self.processingTaskIdentifier, privacy: .public)")
    }

    private func handleBGTask(_ bgTask: BGTask) async {
        guard let app = boundApp, let context = boundContainer?.mainContext else {
            bgTask.setTaskCompleted(success: false)
            return
        }
        log.info("BGTask woke app: \(bgTask.identifier, privacy: .public)")
        var activeWorkerIDs: [UUID] = []
        let work = Task { @MainActor in
            if !app.didBootstrap {
                await app.bootstrap(context: context)
            }
            let due = self.dueSchedules(in: context)
            guard !due.isEmpty else { return true }
            var allOK = true
            for schedule in due {
                guard !Task.isCancelled else { return false }
                let task = self.startScheduledRun(schedule, app: app, context: context, isBackgroundWake: true)
                if let task {
                    activeWorkerIDs.append(task.id)
                    await app.tasks.waitForCompletion(of: task.id)
                    if case .failed = task.status { allOK = false }
                }
            }
            return allOK
        }
        bgTask.expirationHandler = {
            work.cancel()
            Task { @MainActor in
                for id in activeWorkerIDs { app.tasks.cancel(id) }
            }
        }
        let succeeded = await work.value
        await rescheduleAll(context: context)
        bgTask.setTaskCompleted(success: !Task.isCancelled && succeeded)
    }

    // MARK: Scheduling timers, BGTask requests & fallback reminders

    /// Recomputes missing `nextRunAt` values, arms the foreground timer, submits `BGTaskScheduler`
    /// requests, and syncs exact-time fallback local notifications.
    func rescheduleAll(context: ModelContext) async {
        let all = (try? context.fetch(FetchDescriptor<ScheduledTask>(sortBy: [SortDescriptor(\.createdAt)]))) ?? []
        let assistants = (try? context.fetch(FetchDescriptor<Assistant>())) ?? []
        let assistantNames = Dictionary(uniqueKeysWithValues: assistants.map { ($0.id, $0.name) })
        let validAssistantIDs = Set(assistants.map(\.id))

        let now = Date()
        var mutated = false
        for schedule in all {
            if !validAssistantIDs.contains(schedule.assistantID) {
                context.delete(schedule)
                mutated = true
                continue
            }
            if schedule.enabled && schedule.nextRunAt == nil {
                schedule.nextRunAt = schedule.computeNextRun(after: now)
                mutated = true
            }
        }
        if mutated { try? context.save() }

        let active = all.filter { $0.enabled && validAssistantIDs.contains($0.assistantID) && $0.nextRunAt != nil }
        let earliest = active.compactMap(\.nextRunAt).min()

        scheduleBGRequests(earliest: earliest)
        armForegroundTimer(earliest: earliest)
        await NotificationService.shared.syncFallbackReminders(schedules: active, assistantNames: assistantNames)
        onSchedulesChanged?()
    }

    private func scheduleBGRequests(earliest: Date?) {
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.refreshTaskIdentifier)
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.processingTaskIdentifier)
        guard let earliest else { return }

        let begin = max(Date().addingTimeInterval(30), earliest)
        let refresh = BGAppRefreshTaskRequest(identifier: Self.refreshTaskIdentifier)
        refresh.earliestBeginDate = begin
        do {
            try BGTaskScheduler.shared.submit(refresh)
        } catch {
            // Expected on simulator where BGTaskScheduler isn't supported; harmless.
            log.debug("BGAppRefreshTaskRequest submit skipped/failed: \(error.localizedDescription, privacy: .public)")
        }

        let processing = BGProcessingTaskRequest(identifier: Self.processingTaskIdentifier)
        processing.earliestBeginDate = begin
        processing.requiresNetworkConnectivity = true
        processing.requiresExternalPower = false
        try? BGTaskScheduler.shared.submit(processing)
    }

    private func armForegroundTimer(earliest: Date?) {
        foregroundTimer?.cancel()
        foregroundTimer = nil
        guard let earliest else { return }
        let delay = max(1, earliest.timeIntervalSinceNow)
        foregroundTimer = Task { [weak self] in
            // Sleep in bounded slices (max 1 hour) so clock/timezone changes don't drift.
            let slice = min(delay, 3600)
            try? await Task.sleep(for: .seconds(slice))
            guard !Task.isCancelled, let self, let app = self.boundApp, let context = self.boundContainer?.mainContext else { return }
            await self.runDueTasks(app: app, context: context)
        }
    }

    // MARK: Running scheduled tasks

    func dueSchedules(in context: ModelContext, asOf now: Date = Date()) -> [ScheduledTask] {
        let all = (try? context.fetch(FetchDescriptor<ScheduledTask>(sortBy: [SortDescriptor(\.nextRunAt)]))) ?? []
        return all.filter { schedule in
            schedule.enabled
                && !runningScheduleIDs.contains(schedule.id)
                && (schedule.nextRunAt.map { $0 <= now } ?? false)
        }
    }

    /// Runs every enabled schedule whose `nextRunAt` has passed, then reschedules the next wake.
    func runDueTasks(app: AppModel, context: ModelContext) async {
        let due = dueSchedules(in: context)
        for schedule in due {
            _ = startScheduledRun(schedule, app: app, context: context, isBackgroundWake: false)
        }
        await rescheduleAll(context: context)
    }

    /// Launches one scheduled task through `BackgroundTaskManager` immediately.
    @discardableResult
    func runNow(_ schedule: ScheduledTask, app: AppModel, context: ModelContext, speakOnDelivery: Bool = false) -> BackgroundTask? {
        let task = startScheduledRun(schedule, app: app, context: context, isBackgroundWake: false, speakOnDelivery: speakOnDelivery)
        Task { await rescheduleAll(context: context) }
        return task
    }

    @discardableResult
    private func startScheduledRun(
        _ schedule: ScheduledTask,
        app: AppModel,
        context: ModelContext,
        isBackgroundWake: Bool,
        speakOnDelivery: Bool = false
    ) -> BackgroundTask? {
        guard !runningScheduleIDs.contains(schedule.id) else { return nil }
        let targetAssistantID = schedule.assistantID
        guard let assistant = (try? context.fetch(FetchDescriptor<Assistant>(predicate: #Predicate { $0.id == targetAssistantID })))?.first else {
            return nil
        }

        // Reuse the originating conversation if it still exists; otherwise create a dedicated one.
        let conversation: Conversation
        if let existingID = schedule.conversationID,
           let found = (try? context.fetch(FetchDescriptor<Conversation>(predicate: #Predicate { $0.id == existingID })))?.first {
            conversation = found
        } else {
            let fresh = Conversation(assistant: assistant, title: schedule.title)
            context.insert(fresh)
            schedule.conversationID = fresh.id
            conversation = fresh
        }

        let scheduledOccurrence = schedule.nextRunAt
        let now = Date()
        schedule.lastRunAt = now
        schedule.updatedAt = now
        if schedule.kind == .once {
            schedule.enabled = false
            schedule.nextRunAt = nil
        } else {
            schedule.nextRunAt = schedule.computeNextRun(after: now)
        }
        try? context.save()

        runningScheduleIDs.insert(schedule.id)
        let scheduleID = schedule.id
        let scheduleTitle = schedule.title
        let notify = schedule.notifyOnComplete
        let assistantName = assistant.name
        let assistantID = assistant.id
        let conversationID = conversation.id

        Task {
            await NotificationService.shared.clearFallbackNotifications(for: scheduleID, occurrence: scheduledOccurrence)
        }

        let scheduledPrompt = """
        [Scheduled task "\(scheduleTitle)" running on \(now.formatted(date: .complete, time: .shortened)). \
        Fetch fresh, up-to-date information using your tools (such as web_search/web_fetch or MCP servers) \
        and give a clear, concise update the user can scan from a notification or read in chat.]

        \(schedule.prompt)
        """

        let bgTask = app.tasks.enqueue(
            title: scheduleTitle,
            prompt: scheduledPrompt,
            kind: BackgroundTask.inferredKind(from: scheduleTitle + " " + schedule.prompt),
            assistant: assistant,
            conversationID: conversationID,
            originatedByVoice: false,
            recentHistory: [],
            openAppContext: nil,
            scheduledTaskID: scheduleID,
            speakOnDelivery: speakOnDelivery,
            app: app,
            context: context
        ) { [weak self] finishedTask in
            guard let self else { return }
            self.runningScheduleIDs.remove(scheduleID)
            let targetID = scheduleID
            if let liveSchedule = (try? context.fetch(FetchDescriptor<ScheduledTask>(predicate: #Predicate { $0.id == targetID })))?.first {
                liveSchedule.runCount += 1
                liveSchedule.updatedAt = Date()
                if let err = finishedTask.status.errorMessage {
                    liveSchedule.lastRunError = err
                } else {
                    liveSchedule.lastRunError = ""
                    liveSchedule.lastRunSummary = finishedTask.resultText
                    liveSchedule.lastAppID = finishedTask.appIDs.last ?? ""
                }
                try? context.save()
            }
            self.onSchedulesChanged?()

            if notify && finishedTask.status.isDeliverable {
                let route = NotificationRoute(
                    assistantID: assistantID,
                    conversationID: conversationID,
                    scheduleID: scheduleID,
                    messageID: finishedTask.persistedMessageID,
                    appShortID: finishedTask.appIDs.last,
                    action: .openResult
                )
                Task {
                    await NotificationService.shared.postResultNotification(
                        title: scheduleTitle,
                        subtitle: assistantName,
                        body: finishedTask.resultText,
                        route: route
                    )
                }
            }
            if !isBackgroundWake {
                Task { await self.rescheduleAll(context: context) }
            }
        }
        onSchedulesChanged?()
        return bgTask
    }

    // MARK: Deep-link routing

    func handleNotificationRoute(_ route: NotificationRoute, app: AppModel, context: ModelContext) {
        let targetAssistantID = route.assistantID
        guard let assistant = (try? context.fetch(FetchDescriptor<Assistant>(predicate: #Predicate { $0.id == targetAssistantID })))?.first else {
            return
        }

        var targetConversationID = route.conversationID
        var dueSchedule: ScheduledTask?
        if let scheduleID = route.scheduleID {
            let sid = scheduleID
            dueSchedule = (try? context.fetch(FetchDescriptor<ScheduledTask>(predicate: #Predicate { $0.id == sid })))?.first
            if targetConversationID == nil { targetConversationID = dueSchedule?.conversationID }
        }

        if targetConversationID == nil {
            if let latest = assistant.latestConversation {
                targetConversationID = latest.id
            } else {
                let fresh = Conversation(assistant: assistant, title: dueSchedule?.title ?? "New conversation")
                context.insert(fresh)
                if let dueSchedule { dueSchedule.conversationID = fresh.id }
                try? context.save()
                targetConversationID = fresh.id
            }
        }

        if let targetConversationID {
            app.openConversationRequest = .init(
                assistantID: assistant.id,
                conversationID: targetConversationID,
                appShortID: route.appShortID,
                speakMessageID: route.messageID,
                speakResponse: route.action == .openResult
            )
            // Mark any unread background completions for this conversation as read.
            for task in app.tasks.tasks(for: assistant.id) where task.conversationID == targetConversationID {
                app.tasks.markRead(task.id)
                app.tasks.dismissFromBar(task.id)
            }
        }

        if route.action == .runDue, let dueSchedule, dueSchedule.enabled {
            _ = runNow(dueSchedule, app: app, context: context, speakOnDelivery: true)
        }
    }

    // MARK: Cleanup

    func deleteSchedules(forAssistant assistantID: UUID, context: ModelContext) {
        let targetID = assistantID
        let matching = (try? context.fetch(FetchDescriptor<ScheduledTask>(predicate: #Predicate { $0.assistantID == targetID }))) ?? []
        for schedule in matching {
            let sid = schedule.id
            Task { await NotificationService.shared.clearFallbackNotifications(for: sid) }
            context.delete(schedule)
        }
        try? context.save()
        Task { await rescheduleAll(context: context) }
    }
}
