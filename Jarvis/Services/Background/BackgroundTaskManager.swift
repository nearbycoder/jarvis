import Foundation
import Observation
import OSLog
import SwiftData
import UIKit

/// Coordinates concurrent background Pi agent sessions ("multi-processor" execution) so heavy tasks
/// like building apps, writing documents or deep research run in parallel while the user keeps
/// talking in the foreground conversation.
@MainActor
@Observable
final class BackgroundTaskManager {
    /// Maximum number of background workers allowed to run at the same time.
    var maxConcurrentWorkers = 4
    /// Newest first: active tasks plus recent finished tasks for inspection.
    private(set) var tasks: [BackgroundTask] = []

    /// Optional Pi runtime override used by automated self-tests against the mock backend.
    @ObservationIgnored var runtimeOverride: PiRuntime?
    /// Invoked whenever a task changes lifecycle state (started, completed, failed, cancelled).
    @ObservationIgnored var onTaskStateChanged: ((BackgroundTask) -> Void)?

    @ObservationIgnored private var runners: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var sessions: [UUID: PiSession] = [:]
    @ObservationIgnored private var completionHandlers: [UUID: (BackgroundTask) -> Void] = [:]
    @ObservationIgnored private var completionWaiters: [UUID: [CheckedContinuation<Void, Never>]] = [:]
    @ObservationIgnored private var pendingJobs: [PendingJob] = []
    @ObservationIgnored private let log = Logger(subsystem: "app.jarvis", category: "BackgroundTasks")
    @ObservationIgnored private static let maxRetainedFinished = 20

    private struct PendingJob {
        let task: BackgroundTask
        let assistant: Assistant
        let recentHistory: [PiChatMessage]
        let openAppContext: String?
        let app: AppModel
        let context: ModelContext
    }

    // MARK: Queries

    var activeTasks: [BackgroundTask] {
        tasks.filter { $0.status.isActive }
    }

    var runningCount: Int {
        tasks.count { $0.status == .running }
    }

    var queuedCount: Int {
        tasks.count { $0.status == .queued }
    }

    var hasActiveTasks: Bool {
        tasks.contains { $0.status.isActive }
    }

    func tasks(for assistantID: UUID) -> [BackgroundTask] {
        tasks.filter { $0.assistantID == assistantID }
    }

    func activeTasks(for assistantID: UUID) -> [BackgroundTask] {
        tasks.filter { $0.assistantID == assistantID && $0.status.isActive }
    }

    /// Tasks shown in the inline strip above the composer for one assistant:
    /// all active tasks plus recently finished ones that haven't been dismissed from the bar.
    func barTasks(for assistantID: UUID, conversationID: UUID) -> [BackgroundTask] {
        tasks.filter { task in
            guard task.assistantID == assistantID, !task.isDismissedFromBar else { return false }
            if task.status.isActive { return true }
            if task.isUnread { return true }
            // Keep completed/failed pills briefly visible for this conversation until dismissed if they hold an app/file or error.
            if task.conversationID == conversationID, !task.isDelivered, task.status.isDeliverable { return true }
            return false
        }
    }

    /// Completed or failed tasks for a conversation waiting to be delivered back into the chat.
    /// Returned oldest-finished first so announcements happen in completion order.
    func undeliveredTasks(forConversation conversationID: UUID) -> [BackgroundTask] {
        tasks
            .filter { $0.conversationID == conversationID && $0.status.isDeliverable && !$0.isDelivered }
            .sorted { ($0.finishedAt ?? $0.createdAt) < ($1.finishedAt ?? $1.createdAt) }
    }

    /// Completed or failed tasks that finished while the user was away from their conversation.
    var unreadCompletedTasks: [BackgroundTask] {
        tasks.filter { $0.status.isDeliverable && $0.isUnread }
    }

    func find(_ query: String, assistantID: UUID) -> BackgroundTask? {
        let key = query.trimmingCharacters(in: CharacterSet(charactersIn: "[] ")).lowercased()
        let scoped = tasks(for: assistantID)
        if let exact = scoped.first(where: { $0.shortID == key }) { return exact }
        if let exactTitle = scoped.first(where: { $0.title.lowercased() == key }) { return exactTitle }
        return scoped.first(where: { $0.title.lowercased().contains(key) })
    }

    // MARK: Enqueue & Adopt

    /// Starts (or queues, if at capacity) a background Pi agent worker for `prompt`.
    @discardableResult
    func enqueue(
        title: String,
        prompt: String,
        kind: BackgroundTask.Kind,
        assistant: Assistant,
        conversationID: UUID,
        originatedByVoice: Bool,
        recentHistory: [PiChatMessage] = [],
        openAppContext: String? = nil,
        scheduledTaskID: UUID? = nil,
        speakOnDelivery: Bool = false,
        app: AppModel,
        context: ModelContext,
        onComplete: ((BackgroundTask) -> Void)? = nil
    ) -> BackgroundTask {
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let task = BackgroundTask(
            title: cleanTitle.isEmpty ? Self.fallbackTitle(from: prompt) : cleanTitle,
            prompt: prompt,
            kind: kind,
            assistant: assistant,
            conversationID: conversationID,
            originatedByVoice: originatedByVoice,
            scheduledTaskID: scheduledTaskID,
            speakOnDelivery: speakOnDelivery
        )
        if let onComplete { completionHandlers[task.id] = onComplete }
        insert(task)
        pendingJobs.append(PendingJob(
            task: task,
            assistant: assistant,
            recentHistory: recentHistory,
            openAppContext: openAppContext,
            app: app,
            context: context
        ))
        pumpQueue()
        onTaskStateChanged?(task)
        return task
    }

    /// Suspends until the task with `taskID` reaches a finished state (completed, failed, or cancelled).
    func waitForCompletion(of taskID: UUID) async {
        guard let task = tasks.first(where: { $0.id == taskID }), task.status.isActive else { return }
        await withCheckedContinuation { continuation in
            completionWaiters[taskID, default: []].append(continuation)
        }
    }

    /// Adopts an already-streaming foreground `PiSession` + runner task as a background task so the
    /// foreground conversation immediately becomes free for the user's next question.
    func registerDetached(
        _ task: BackgroundTask,
        runner: Task<Void, Never>,
        session: PiSession
    ) {
        task.status = .running
        task.startedAt = task.createdAt
        if task.activityText == "Queued…" {
            task.activityText = task.kind.activeVerb
        }
        insert(task)
        runners[task.id] = runner
        sessions[task.id] = session
        onTaskStateChanged?(task)
    }

    /// Completes a detached foreground turn once its stream finishes.
    func finishDetached(
        _ task: BackgroundTask,
        fullText: String,
        failure: String?,
        wasCancelled: Bool,
        app: AppModel,
        context: ModelContext
    ) {
        let session = sessions.removeValue(forKey: task.id)
        runners.removeValue(forKey: task.id)
        session?.close()
        if task.status.isActive {
            completeTask(task, fullText: fullText, failure: failure, wasCancelled: wasCancelled, app: app, context: context)
        }
        pumpQueue()
    }

    // MARK: Control

    func cancel(_ taskID: UUID) {
        guard let task = tasks.first(where: { $0.id == taskID }), task.status.isActive else { return }
        pendingJobs.removeAll { $0.task.id == taskID }
        task.status = .cancelled
        task.finishedAt = Date()
        task.activityText = "Cancelled"
        task.isUnread = false
        task.isDelivered = true
        task.tools = task.tools.map { var t = $0; t.isRunning = false; return t }
        if let session = sessions.removeValue(forKey: taskID) {
            session.abort()
            session.close()
        }
        runners.removeValue(forKey: taskID)?.cancel()
        notifyCompletion(for: task)
        pumpQueue()
        onTaskStateChanged?(task)
    }

    @discardableResult
    func cancel(matching query: String, assistantID: UUID) -> [BackgroundTask] {
        let cleaned = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if cleaned == "all" || cleaned == "*" {
            let active = activeTasks(for: assistantID)
            for task in active { cancel(task.id) }
            return active
        }
        if let match = find(query, assistantID: assistantID), match.status.isActive {
            cancel(match.id)
            return [match]
        }
        return []
    }

    func cancelAll(for assistantID: UUID? = nil) {
        let targets = tasks.filter { task in
            task.status.isActive && (assistantID == nil || task.assistantID == assistantID)
        }
        for task in targets { cancel(task.id) }
    }

    @discardableResult
    func retry(_ taskID: UUID, app: AppModel, context: ModelContext) -> BackgroundTask? {
        guard let old = tasks.first(where: { $0.id == taskID }), old.status.isFinished else { return nil }
        let targetAssistantID = old.assistantID
        guard let assistant = (try? context.fetch(FetchDescriptor<Assistant>(predicate: #Predicate { $0.id == targetAssistantID })))?.first else {
            return nil
        }
        old.isDismissedFromBar = true
        old.isUnread = false
        return enqueue(
            title: old.title,
            prompt: old.prompt,
            kind: old.kind,
            assistant: assistant,
            conversationID: old.conversationID,
            originatedByVoice: old.originatedByVoice,
            app: app,
            context: context
        )
    }

    func dismissFromBar(_ taskID: UUID) {
        guard let task = tasks.first(where: { $0.id == taskID }) else { return }
        task.isDismissedFromBar = true
        task.isUnread = false
    }

    func markRead(_ taskID: UUID) {
        guard let task = tasks.first(where: { $0.id == taskID }) else { return }
        task.isUnread = false
    }

    func clearFinished(for assistantID: UUID? = nil) {
        tasks.removeAll { task in
            task.status.isFinished && (assistantID == nil || task.assistantID == assistantID)
        }
    }

    // MARK: Persistence & Delivery

    /// Persists a finished background task into `conversation` if it hasn't been saved yet.
    @discardableResult
    func persistIfNeeded(_ task: BackgroundTask, into conversation: Conversation, context: ModelContext) -> ChatMessage? {
        guard task.status.isDeliverable, !task.isDelivered else { return nil }
        task.isDelivered = true
        let text = task.resultText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        let message = ChatMessage(
            role: "assistant",
            text: text,
            toolCalls: task.usedToolNames,
            isError: task.status.errorMessage != nil
        )
        message.backgroundTaskTitle = task.title
        message.toolContext = task.toolContext.joined(separator: "\n")
        message.fileIDs = task.fileIDs
        message.appIDs = task.appIDs
        message.conversation = conversation
        context.insert(message)
        conversation.updatedAt = Date()
        try? context.save()
        task.persistedMessageID = message.id
        return message
    }

    /// Saves any completed-but-undelivered tasks for a conversation before the user leaves it,
    /// so no finished background work is ever lost.
    func flushUndelivered(forConversation conversationID: UUID, context: ModelContext) {
        let waiting = undeliveredTasks(forConversation: conversationID)
        guard !waiting.isEmpty else { return }
        let targetID = conversationID
        guard let conversation = (try? context.fetch(FetchDescriptor<Conversation>(predicate: #Predicate { $0.id == targetID })))?.first else {
            for task in waiting { task.isDelivered = true }
            return
        }
        for task in waiting {
            _ = persistIfNeeded(task, into: conversation, context: context)
        }
    }

    // MARK: Queue & Worker execution

    private func insert(_ task: BackgroundTask) {
        tasks.insert(task, at: 0)
        pruneHistory()
    }

    private func pruneHistory() {
        let finished = tasks.filter { $0.status.isFinished && $0.isDelivered && !$0.isUnread }
        if finished.count > Self.maxRetainedFinished {
            let dropIDs = Set(finished.dropFirst(Self.maxRetainedFinished).map(\.id))
            tasks.removeAll { dropIDs.contains($0.id) }
        }
    }

    private func pumpQueue() {
        while runningCount < maxConcurrentWorkers, !pendingJobs.isEmpty {
            let job = pendingJobs.removeFirst()
            guard job.task.status == .queued else { continue }
            guard job.assistant.modelContext != nil, !job.assistant.isDeleted else {
                job.task.status = .cancelled
                job.task.finishedAt = Date()
                job.task.isDelivered = true
                notifyCompletion(for: job.task)
                continue
            }
            startWorker(job)
        }
    }

    private func startWorker(_ job: PendingJob) {
        let task = job.task
        task.status = .running
        task.startedAt = Date()
        task.activityText = task.kind.activeVerb
        let runner = Task { [weak self] in
            guard let self else { return }
            await self.runWorker(job)
        }
        runners[task.id] = runner
        onTaskStateChanged?(task)
    }

    private func runWorker(_ job: PendingJob) async {
        let task = job.task
        let assistant = job.assistant
        let app = job.app
        let context = job.context
        var session: PiSession?
        var fullText = ""
        var failure: String?

        defer {
            session?.close()
            sessions.removeValue(forKey: task.id)
            runners.removeValue(forKey: task.id)
            if task.status.isActive {
                completeTask(task, fullText: fullText, failure: failure, wasCancelled: Task.isCancelled, app: app, context: context)
            }
            pumpQueue()
        }

        do {
            let runtime = runtimeOverride ?? app.pi
            if runtimeOverride == nil {
                guard app.auth.isSignedIn else { throw AuthError.notSignedIn }
                try await app.ensurePi()
            } else {
                try await runtime.start()
            }
            try Task.checkCancellation()

            let modelId: String
            if runtimeOverride != nil {
                modelId = assistant.modelId.isEmpty ? "gpt-6.2-sol" : assistant.modelId
            } else {
                modelId = await app.resolvedModelId(for: assistant)
            }
            try Task.checkCancellation()

            let servers = await app.mcp.resolvedConfigs(for: Self.enabledServers(for: assistant, in: context))
            try Task.checkCancellation()

            let toolbox = AssistantToolbox(assistant: assistant, context: context)
            let appsToolbox = AppsToolbox(context: context, assistantID: assistant.id) { nil }
            let voiceToolbox = VoiceToolbox(assistant: assistant, app: app, context: context)
            var sections = toolbox.sections
            sections["voice"] = voiceToolbox.section
            if assistant.nativeToolsEnabled { sections["apps"] = appsToolbox.section }

            let nativeTools = app.nativeTools(for: assistant)
                + toolbox.tools()
                + voiceToolbox.workerTools()
                + (assistant.nativeToolsEnabled ? appsToolbox.tools(includeLiveCanvasTools: false) : [])

            let workerSessionID = "bg-\(task.shortID)-\(UUID().uuidString.prefix(6))"
            let config = PiSessionConfig(
                id: workerSessionID,
                systemPrompt: Self.workerSystemPrompt(for: assistant, task: task, context: context)
                    + AssistantToolbox.guide
                    + VoiceToolbox.workerGuide
                    + (assistant.nativeToolsEnabled ? AppsToolbox.guide : ""),
                modelId: modelId,
                reasoning: assistant.reasoningEffort == "off" ? nil : assistant.reasoningEffort,
                history: job.recentHistory,
                mcpServers: servers,
                nativeTools: nativeTools,
                sections: sections
            )

            let created = try await runtime.makeSession(config)
            guard !Task.isCancelled, task.status == .running else {
                created.close()
                return
            }
            session = created
            sessions[task.id] = created

            var workerPrompt = task.prompt
            if let openAppContext = job.openAppContext, !openAppContext.isEmpty {
                workerPrompt = "\(openAppContext)\n\n\(workerPrompt)"
            }

            var lastUIUpdate: ContinuousClock.Instant?
            for try await event in created.send(workerPrompt) {
                if Task.isCancelled || task.status != .running { break }
                switch event {
                case .thinkingDelta:
                    if !task.tools.contains(where: \.isRunning) {
                        task.activityText = "Thinking…"
                    }
                case .toolPreparing(let name):
                    task.activityText = BackgroundTask.preparingLabel(for: name)
                case .toolStarted(let id, let name, _):
                    task.tools.append(.init(id: id, name: name, isRunning: true, isError: false))
                    task.activityText = BackgroundTask.runningLabel(for: name)
                    if !fullText.isEmpty && !fullText.hasSuffix("\n") {
                        fullText += "\n\n"
                    }
                case .toolFinished(let id, let name, let output, let isError):
                    if let index = task.tools.firstIndex(where: { $0.id == id }) {
                        task.tools[index].isRunning = false
                        task.tools[index].isError = isError
                    }
                    if !isError {
                        task.recordToolContext(name: name, output: output)
                        if name == "create_html_file" {
                            for fileID in GeneratedFiles.ids(inToolOutput: output) where !task.fileIDs.contains(fileID) {
                                task.fileIDs.append(fileID)
                            }
                        }
                        if ["create_app", "update_app", "revert_app"].contains(name) {
                            for appID in AppsToolbox.ids(inToolOutput: output) where !task.appIDs.contains(appID) {
                                task.appIDs.append(appID)
                            }
                        }
                        if ["clone_voice_from_url", "set_assistant_voice"].contains(name),
                           let voiceName = VoiceToolbox.voiceName(inToolOutput: output) {
                            task.clonedVoiceName = voiceName
                        }
                    }
                    if !task.tools.contains(where: \.isRunning) {
                        task.activityText = task.kind.activeVerb
                    }
                case .textDelta(let delta):
                    fullText += delta
                    task.activityText = "Wrapping up…"
                    let now = ContinuousClock.now
                    if lastUIUpdate == nil || (now - lastUIUpdate!) >= .milliseconds(80) {
                        task.streamingText = fullText
                        lastUIUpdate = now
                    }
                case .messageCompleted:
                    break
                case .agentEnd:
                    break
                case .error(let message):
                    failure = message
                }
            }
        } catch is CancellationError {
            return
        } catch {
            failure = error.localizedDescription
        }
    }

    private func completeTask(
        _ task: BackgroundTask,
        fullText: String,
        failure: String?,
        wasCancelled: Bool,
        app: AppModel,
        context: ModelContext
    ) {
        task.tools = task.tools.map { var t = $0; t.isRunning = false; return t }
        task.finishedAt = Date()
        let trimmed = fullText.trimmingCharacters(in: .whitespacesAndNewlines)

        if wasCancelled || task.status == .cancelled {
            task.status = .cancelled
            task.activityText = "Cancelled"
            task.isDelivered = true
            task.isUnread = false
            notifyCompletion(for: task)
            onTaskStateChanged?(task)
            return
        }

        if let failure {
            let friendly = ConversationController.friendlyError(failure)
            task.status = .failed(friendly)
            task.activityText = "Failed"
            task.resultText = "I couldn't finish \(task.title): \(friendly)"
            task.streamingText = ""
            task.isUnread = true
            log.error("Background task \(task.shortID, privacy: .public) failed: \(failure, privacy: .public)")
        } else {
            let finalSummary = trimmed.isEmpty ? Self.fallbackCompletionText(for: task, context: context) : trimmed
            task.status = .completed
            task.resultText = finalSummary
            task.streamingText = finalSummary
            task.activityText = task.completionSummaryBadge
            task.isUnread = true
            log.info("Background task \(task.shortID, privacy: .public) completed in \(task.elapsedLabel(), privacy: .public)")
        }

        // If the user is no longer on this task's conversation (or the app is backgrounded), persist right away.
        let isBackgrounded = UIApplication.shared.applicationState == .background
        let isViewingConversation = !isBackgrounded
            && app.activeConversation?.conversation.id == task.conversationID
        if !isViewingConversation {
            let targetID = task.conversationID
            if let conversation = (try? context.fetch(FetchDescriptor<Conversation>(predicate: #Predicate { $0.id == targetID })))?.first {
                _ = persistIfNeeded(task, into: conversation, context: context)
            } else {
                task.isDelivered = true
            }
        }

        // Non-scheduled background tasks (e.g. building an app) also notify if the user left Jarvis.
        if task.scheduledTaskID == nil,
           isBackgrounded,
           task.status.isDeliverable {
            let route = NotificationRoute(
                assistantID: task.assistantID,
                conversationID: task.conversationID,
                messageID: task.persistedMessageID,
                appShortID: task.appIDs.last,
                action: .openResult
            )
            let title = task.title
            let subtitle = task.assistantName
            let body = task.resultText
            Task {
                await NotificationService.shared.postResultNotification(
                    title: title,
                    subtitle: subtitle,
                    body: body,
                    route: route
                )
            }
        }

        notifyCompletion(for: task)
        onTaskStateChanged?(task)
        pruneHistory()
    }

    private func notifyCompletion(for task: BackgroundTask) {
        if let handler = completionHandlers.removeValue(forKey: task.id) {
            handler(task)
        }
        if let waiters = completionWaiters.removeValue(forKey: task.id) {
            for waiter in waiters { waiter.resume() }
        }
    }

    // MARK: Prompt & Helpers

    private static func workerSystemPrompt(for assistant: Assistant, task: BackgroundTask, context: ModelContext) -> String {
        let now = Date.now.formatted(date: .complete, time: .shortened)
        let language = voiceLanguageName(for: assistant, in: context)
        return """
        \(assistant.systemPrompt)

        # Background worker role
        You are running as a background worker for \(assistant.name) while the user continues talking in the main voice conversation.
        Your assigned task: "\(task.title)" (kind: \(task.kind.rawValue)).
        - Complete this task thoroughly end-to-end using your tools (`create_app`, `read_app`, `update_app`, `create_html_file`, `search_voice_clips`, `clone_voice_from_url`, `set_assistant_voice`, `web_search`, `web_fetch`, `image_search`, memory, skills, MCP servers).
        - Make sensible, polished defaults instead of asking clarifying questions, so you deliver a finished working result.
        - Your final reply will be delivered directly back into the main conversation and spoken aloud in \(language), possibly after the user talked about something else in the meantime.
        - Start your final reply naturally so the user immediately knows what finished (e.g. "Your \(task.title) is ready — ..." or "I finished \(task.title) — ...").
        - Keep your final reply concise (one to three spoken sentences) unless detailed findings were requested; write numbers and units naturally for speech, no emoji or raw URLs in sentences, and never paste HTML or code into your reply.
        - You may include compact markdown (a short list, **bold** key facts, a table, or verified image URLs) when it genuinely helps on screen.

        Current date and time: \(now) (\(TimeZone.current.identifier)). User locale: \(Locale.current.identifier).
        """
    }

    private static func voiceLanguageName(for assistant: Assistant, in context: ModelContext) -> String {
        guard let id = assistant.voiceID,
              let voice = (try? context.fetch(FetchDescriptor<VoiceProfile>(predicate: #Predicate { $0.id == id })))?.first
        else { return "English" }
        return voice.languageDisplayName
    }

    private static func enabledServers(for assistant: Assistant, in context: ModelContext) -> [MCPServer] {
        let ids = Set(assistant.mcpServerIDs)
        guard !ids.isEmpty else { return [] }
        let all = (try? context.fetch(FetchDescriptor<MCPServer>())) ?? []
        return all.filter { ids.contains($0.id) && $0.enabled }
    }

    private static func fallbackCompletionText(for task: BackgroundTask, context: ModelContext) -> String {
        if let appID = task.appIDs.last,
           let app = (try? context.fetch(FetchDescriptor<CanvasApp>(predicate: #Predicate { $0.shortID == appID })))?.first {
            return "Your \(app.name) app is ready."
        }
        if !task.clonedVoiceName.isEmpty {
            return "All set — I cloned \(task.clonedVoiceName) and switched my voice to it. How do I sound?"
        }
        if !task.fileIDs.isEmpty {
            return "Your \(task.title) document is ready."
        }
        return "Finished \(task.title)."
    }

    static func fallbackTitle(from text: String) -> String {
        let words = text.split(whereSeparator: \.isWhitespace).prefix(5).joined(separator: " ")
        return words.isEmpty ? "Background task" : (words.count < text.count ? words + "…" : words)
    }
}
