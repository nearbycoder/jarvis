import Foundation
import SwiftData

/// Native tools and dynamic `<scheduled_tasks>` prompt section letting the user ask an assistant
/// in natural speech to schedule recurring or one-shot checks with push notifications back to the chat.
@MainActor
final class ScheduleToolbox {
    private let assistant: Assistant
    private let conversationID: UUID
    private let app: AppModel
    private let context: ModelContext

    init(assistant: Assistant, conversationID: UUID, app: AppModel, context: ModelContext) {
        self.assistant = assistant
        self.conversationID = conversationID
        self.app = app
        self.context = context
    }

    var schedules: [ScheduledTask] {
        let ownerID = assistant.id
        return (try? context.fetch(FetchDescriptor<ScheduledTask>(
            predicate: #Predicate { $0.assistantID == ownerID },
            sortBy: [SortDescriptor(\.createdAt)]
        ))) ?? []
    }

    static let guide = """

    # Scheduled tasks (recurring & timed checks)
    You can schedule tasks to run automatically on the user's iPhone and send a notification when results \
    are ready; tapping the notification jumps straight back to this conversation (see <scheduled_tasks>).
    - Use `create_scheduled_task` whenever the user asks you to check, summarize, research, or remind them \
      about something on a schedule or at a future time (for example: "every day at 8am give me tech news \
      about AI", "check my tasks every weekday at 9", "every 3 hours check...", or "tomorrow at 7am check...").
    - Pass a short `title` (2–6 words), a complete self-contained `prompt` describing what to look up and \
      summarize on each run, and the schedule parameters in the user's local time zone.
    - After creating a schedule, confirm the exact schedule in one concise sentence and let them know you'll \
      send a notification when each update is ready.
    - Use `list_scheduled_tasks`, `update_scheduled_task` (to pause, resume, reschedule, or edit), \
      `delete_scheduled_task`, or `run_scheduled_task_now` when asked to manage existing schedules.
    """

    /// Dynamic `<scheduled_tasks>` section updated in place on the live session.
    var section: String {
        let list = schedules
        var text = "<scheduled_tasks>\n"
        if list.isEmpty {
            text += "No scheduled tasks for this assistant yet.\n"
        } else {
            text += "Scheduled tasks ([id] title — schedule — status):\n"
            for item in list.prefix(30) {
                text += "- " + Self.line(item) + "\n"
            }
        }
        return text + "</scheduled_tasks>"
    }

    private static func line(_ item: ScheduledTask) -> String {
        var s = "[\(item.shortID)] \(item.title) — \(item.scheduleDescription)"
        if !item.enabled {
            s += " (paused)"
        } else if let next = item.nextRunAt {
            s += " (next: \(next.formatted(date: .abbreviated, time: .shortened)))"
        }
        if item.runCount > 0, let last = item.lastRunAt {
            s += " · last ran \(last.formatted(date: .abbreviated, time: .shortened))"
        }
        return s
    }

    // MARK: Tools

    nonisolated func tools() -> [PiNativeTool] {
        [
            PiNativeTool(
                name: "create_scheduled_task",
                description: """
                Create a scheduled task that runs automatically on the user's phone and sends a push notification \
                linking back to this chat when the update is ready. Supports daily, weekly, interval, or once schedules.
                """,
                parameters: """
                {"type":"object","properties":{
                  "title":{"type":"string","description":"Short label shown in notifications and the schedules list (2-6 words)"},
                  "prompt":{"type":"string","description":"Complete, self-contained instructions for what to check or fetch on each run"},
                  "schedule_type":{"type":"string","enum":["daily","weekly","interval","once"],"description":"Schedule cadence"},
                  "time":{"type":"string","description":"Local time of day for daily/weekly schedules, e.g. \\"08:00\\" or \\"6:30 PM\\""},
                  "weekdays":{"type":"array","items":{"type":"string"},"description":"Weekdays for weekly schedules, e.g. [\\"mon\\",\\"wed\\",\\"fri\\"] or [\\"weekdays\\"]"},
                  "interval_minutes":{"type":"integer","description":"Repeat interval in minutes (minimum 15) for interval schedules"},
                  "run_at":{"type":"string","description":"Local ISO-8601 date/time for a one-shot schedule, e.g. \\"2026-11-26T08:00:00-06:00\\""},
                  "notify":{"type":"boolean","description":"Send a notification when results are ready (default true)"}
                },"required":["title","prompt","schedule_type"]}
                """
            ) { [self] json in try await self.createScheduledTask(json) },
            PiNativeTool(
                name: "list_scheduled_tasks",
                description: "List all scheduled tasks for this assistant, including their ids, schedules, next run times, and last run status.",
                parameters: #"{"type":"object","properties":{}}"#
            ) { [self] _ in await self.listScheduledTasks() },
            PiNativeTool(
                name: "update_scheduled_task",
                description: "Pause, resume, reschedule, or edit an existing scheduled task by id or title.",
                parameters: """
                {"type":"object","properties":{
                  "id":{"type":"string","description":"Scheduled task short id or title"},
                  "title":{"type":"string"},
                  "prompt":{"type":"string"},
                  "schedule_type":{"type":"string","enum":["daily","weekly","interval","once"]},
                  "time":{"type":"string","description":"Local time, e.g. \\"08:30\\""},
                  "weekdays":{"type":"array","items":{"type":"string"}},
                  "interval_minutes":{"type":"integer"},
                  "run_at":{"type":"string"},
                  "enabled":{"type":"boolean","description":"true to enable/resume, false to pause"},
                  "notify":{"type":"boolean"}
                },"required":["id"]}
                """
            ) { [self] json in try await self.updateScheduledTask(json) },
            PiNativeTool(
                name: "delete_scheduled_task",
                description: "Delete a scheduled task by id or title.",
                parameters: #"{"type":"object","properties":{"id":{"type":"string","description":"Scheduled task short id or title"}},"required":["id"]}"#
            ) { [self] json in try await self.deleteScheduledTask(json) },
            PiNativeTool(
                name: "run_scheduled_task_now",
                description: "Run one of this assistant's scheduled tasks right now in the background.",
                parameters: #"{"type":"object","properties":{"id":{"type":"string","description":"Scheduled task short id or title"}},"required":["id"]}"#
            ) { [self] json in try await self.runScheduledTaskNow(json) },
        ]
    }

    func find(_ query: String) throws -> ScheduledTask {
        let key = query.trimmingCharacters(in: CharacterSet(charactersIn: "[] ")).lowercased()
        let list = schedules
        if let exact = list.first(where: { $0.shortID == key }) { return exact }
        if let title = list.first(where: { $0.title.lowercased() == key }) { return title }
        if let partial = list.first(where: { $0.title.lowercased().contains(key) }) { return partial }
        throw ToolError("No scheduled task matching \"\(query)\". Call list_scheduled_tasks to see existing schedules.")
    }

    func createScheduledTask(_ json: String) async throws -> String {
        let args = try ToolArguments(json)
        let title = try args.requiredString("title")
        let prompt = try args.requiredString("prompt")
        let kindRaw = try args.requiredString("schedule_type").lowercased()
        guard let kind = ScheduledTask.Kind(rawValue: kindRaw) else {
            throw ToolError("Invalid schedule_type \"\(kindRaw)\". Use daily, weekly, interval, or once.")
        }

        var hour = 9
        var minute = 0
        if let timeStr = args.string("time") {
            guard let parsed = ScheduledTask.parseTime(timeStr) else {
                throw ToolError("Couldn't understand time \"\(timeStr)\". Use HH:MM (e.g. 08:00 or 17:30).")
            }
            hour = parsed.hour
            minute = parsed.minute
        }

        var weekdays: [Int] = []
        if let rawDays = args.values["weekdays"] as? [Any] {
            weekdays = ScheduledTask.parseWeekdays(rawDays)
        }
        if kind == .weekly && weekdays.isEmpty {
            throw ToolError("Weekly schedules need at least one weekday (e.g. [\"mon\",\"wed\",\"fri\"]).")
        }

        let intervalMinutes = max(15, args.int("interval_minutes") ?? 60)

        var oneShotDate: Date?
        if kind == .once {
            guard let runAtRaw = args.string("run_at"), let parsed = ScheduledTask.parseDate(runAtRaw) else {
                throw ToolError("One-shot schedules need a valid ISO-8601 `run_at` date and time.")
            }
            oneShotDate = parsed
        }

        let notify = args.bool("notify") ?? true
        let task = ScheduledTask(
            title: title,
            prompt: prompt,
            kind: kind,
            hour: hour,
            minute: minute,
            weekdays: weekdays,
            intervalMinutes: intervalMinutes,
            oneShotDate: oneShotDate,
            assistantID: assistant.id,
            conversationID: conversationID,
            enabled: true,
            notifyOnComplete: notify
        )
        context.insert(task)
        try context.save()

        var permissionNote = ""
        if notify {
            await NotificationService.shared.refreshAuthorizationStatus()
            let status = NotificationService.shared.authorizationStatus
            if status == .notDetermined {
                // Trigger the iOS permission prompt without blocking the assistant's spoken confirmation.
                let app = self.app
                let context = self.context
                Task { @MainActor in
                    if await NotificationService.shared.requestAuthorizationIfNeeded() {
                        await app.schedules.rescheduleAll(context: context)
                    }
                }
                permissionNote = " A notification permission prompt is appearing on screen — let the user know to tap Allow so updates can notify them."
            } else if status == .denied {
                permissionNote = " Notifications are currently off in iOS Settings — let the user know they can enable them in Schedules."
            }
        }
        await app.schedules.rescheduleAll(context: context)

        let nextStr = task.nextRunAt?.formatted(date: .abbreviated, time: .shortened) ?? "pending"
        return "[schedule:\(task.shortID)] Scheduled \"\(task.title)\" (id \(task.shortID)) — \(task.scheduleDescription). Next run: \(nextStr). Results will post to this conversation\(notify ? " with a notification" : "").\(permissionNote)"
    }

    func listScheduledTasks() -> String {
        let list = schedules
        guard !list.isEmpty else { return "No scheduled tasks for \(assistant.name)." }
        return list.map { item in
            var entry = "- " + Self.line(item)
            if !item.lastRunError.isEmpty {
                entry += " (last error: \(item.lastRunError.prefix(80)))"
            } else if !item.lastRunSummary.isEmpty {
                entry += " — last update: \(item.lastRunSummary.replacingOccurrences(of: "\n", with: " ").prefix(120))"
            }
            return entry
        }.joined(separator: "\n")
    }

    func updateScheduledTask(_ json: String) async throws -> String {
        let args = try ToolArguments(json)
        let item = try find(try args.requiredString("id"))
        if let title = args.string("title"), !title.isEmpty { item.title = title }
        if let prompt = args.string("prompt"), !prompt.isEmpty { item.prompt = prompt }
        if let kindRaw = args.string("schedule_type")?.lowercased(), let kind = ScheduledTask.Kind(rawValue: kindRaw) {
            item.kind = kind
        }
        if let timeStr = args.string("time") {
            guard let parsed = ScheduledTask.parseTime(timeStr) else {
                throw ToolError("Couldn't understand time \"\(timeStr)\".")
            }
            item.hour = parsed.hour
            item.minute = parsed.minute
        }
        if let rawDays = args.values["weekdays"] as? [Any] {
            item.weekdays = ScheduledTask.parseWeekdays(rawDays)
        }
        if let interval = args.int("interval_minutes") {
            item.intervalMinutes = max(15, interval)
        }
        if let runAtRaw = args.string("run_at"), let parsed = ScheduledTask.parseDate(runAtRaw) {
            item.oneShotDate = parsed
            item.lastRunAt = nil
        }
        if let enabled = args.bool("enabled") { item.enabled = enabled }
        if let notify = args.bool("notify") { item.notifyOnComplete = notify }
        item.updatedAt = Date()
        item.nextRunAt = item.enabled ? item.computeNextRun(after: Date()) : nil
        try context.save()
        if item.enabled && item.notifyOnComplete {
            let app = self.app
            let context = self.context
            Task { @MainActor in
                if await NotificationService.shared.requestAuthorizationIfNeeded() {
                    await app.schedules.rescheduleAll(context: context)
                }
            }
        }
        await app.schedules.rescheduleAll(context: context)
        let status = item.enabled
            ? "Next run: \(item.nextRunAt?.formatted(date: .abbreviated, time: .shortened) ?? "pending")"
            : "Paused"
        return "Updated [\(item.shortID)] \"\(item.title)\" — \(item.scheduleDescription). \(status)."
    }

    func deleteScheduledTask(_ json: String) async throws -> String {
        let item = try find(try ToolArguments(json).requiredString("id"))
        let title = item.title
        let shortID = item.shortID
        let id = item.id
        context.delete(item)
        try context.save()
        await NotificationService.shared.clearFallbackNotifications(for: id)
        await app.schedules.rescheduleAll(context: context)
        return "Deleted scheduled task [\(shortID)] \"\(title)\"."
    }

    func runScheduledTaskNow(_ json: String) async throws -> String {
        let item = try find(try ToolArguments(json).requiredString("id"))
        guard let bg = app.schedules.runNow(item, app: app, context: context) else {
            return "\"\(item.title)\" is already running."
        }
        return "[task:\(bg.shortID)] Running scheduled task \"\(item.title)\" now in the background. You'll get the update as soon as it finishes."
    }
}
