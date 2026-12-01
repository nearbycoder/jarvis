import Foundation
import SwiftData

/// Native tools and dynamic `<background_tasks>` prompt section exposed to the foreground
/// conversation agent so it can offload heavy work to concurrent background workers, check on
/// them, and cancel them while keeping the voice loop responsive.
@MainActor
final class BackgroundToolbox {
    private let assistant: Assistant
    private let conversationID: UUID
    private let manager: BackgroundTaskManager
    private let app: AppModel
    private let context: ModelContext
    private let originatedByVoice: @MainActor () -> Bool
    private let recentHistory: @MainActor () -> [PiChatMessage]
    private let openAppContext: @MainActor () -> String?

    init(
        assistant: Assistant,
        conversationID: UUID,
        manager: BackgroundTaskManager,
        app: AppModel,
        context: ModelContext,
        originatedByVoice: @escaping @MainActor () -> Bool = { false },
        recentHistory: @escaping @MainActor () -> [PiChatMessage] = { [] },
        openAppContext: @escaping @MainActor () -> String? = { nil }
    ) {
        self.assistant = assistant
        self.conversationID = conversationID
        self.manager = manager
        self.app = app
        self.context = context
        self.originatedByVoice = originatedByVoice
        self.recentHistory = recentHistory
        self.openAppContext = openAppContext
    }

    static let guide = """

    # Background tasks (multi-processing)
    You have parallel background workers so heavy tasks never block this voice conversation. \
    Each background worker is an independent agent with access to apps (`create_app`, `read_app`, `update_app`, `revert_app`), \
    HTML documents (`create_html_file`), voice search & cloning (`search_voice_clips`, `clone_voice_from_url`, `set_assistant_voice`), \
    web search/fetch, image search, memory, skills, and MCP servers.
    - Prefer `start_background_task` whenever the user asks to:
      1. Grab, find, or clone a new voice clip and switch your voice to it (`kind: "voice"`).
      2. Build a new app (`create_app`) or make substantial edits/rewrites to an existing app (`update_app`).
      3. Create a detailed HTML report, itinerary, chart, or document (`create_html_file`).
      4. Run deep multi-step research, thorough comparisons, or anything slow.
      5. Explicitly do something in the background while continuing to talk.
    - Handle quick requests directly in the foreground — do NOT delegate simple questions, normal chat, \
      quick news/weather lookups, memory updates, switching to an already-saved voice (`set_assistant_voice`), \
      or instant live actions on an open app (`list_app_tools` / `call_app_tool`).
    - If the user asks for BOTH a heavy task and a quick question in the same message (for example, \
      "build me a habit tracker app and also what is today's news", or "grab David Attenborough's voice and \
      tell me the weather"), call `start_background_task` for the heavy task AND handle the quick question \
      directly in the same turn.
    - When calling `start_background_task`, give a short `title` (2–5 words) and a complete, self-contained `prompt` \
      with all requirements (including the app's short id if editing an existing app, or any audio URL the user gave). \
      Then confirm in one brief spoken sentence that it's running in the background and you'll come back when it's ready.
    - `<background_tasks>` stays live with running and recent jobs. Use `list_background_tasks` or \
      `check_background_task` if you need fuller details, and `cancel_background_task` if the user asks to stop one.
    """

    /// Dynamic `<background_tasks>` section updated in place on the live foreground session.
    var section: String {
        let scoped = manager.tasks(for: assistant.id)
        var text = "<background_tasks>\n"
        if scoped.isEmpty {
            text += "No background tasks are running or recently finished.\n"
        } else {
            text += "Background tasks ([id] title — status):\n"
            for task in scoped.prefix(12) {
                text += "- " + Self.summaryLine(task) + "\n"
            }
        }
        return text + "</background_tasks>"
    }

    private static func summaryLine(_ task: BackgroundTask) -> String {
        var line = "[\(task.shortID)] \(task.title) (\(task.kind.rawValue))"
        switch task.status {
        case .queued:
            line += " — queued"
        case .running:
            line += " — running (\(task.elapsedLabel()), \(task.activityText))"
        case .completed:
            let delivery = task.isDelivered ? "delivered" : "ready to deliver"
            line += " — completed (\(delivery), \(task.elapsedLabel()))"
            if !task.appIDs.isEmpty { line += " apps: \(task.appIDs.map { "[\($0)]" }.joined(separator: ", "))" }
            if !task.fileIDs.isEmpty { line += " files: \(task.fileIDs.joined(separator: ", "))" }
            let preview = task.resultText.replacingOccurrences(of: "\n", with: " ").prefix(180)
            if !preview.isEmpty { line += " — \(preview)" }
        case .failed(let message):
            line += " — failed: \(message.prefix(140))"
        case .cancelled:
            line += " — cancelled"
        }
        return line
    }

    // MARK: Tools

    nonisolated func tools() -> [PiNativeTool] {
        [
            PiNativeTool(
                name: "start_background_task",
                description: """
                Start a heavy or multi-step task (building or updating an app, creating an HTML document, or deep research) \
                in a parallel background worker so you can reply right away and keep talking with the user. Returns immediately with the task id.
                """,
                parameters: """
                {"type":"object","properties":{
                  "title":{"type":"string","description":"Short human-readable label (2-5 words), e.g. \\"Pomodoro timer app\\""},
                  "prompt":{"type":"string","description":"Complete, self-contained instructions for the background worker, including all user requirements and any relevant app ids"},
                  "kind":{"type":"string","enum":["app","document","research","voice","general"],"description":"Task category (default general)"}
                },"required":["title","prompt"]}
                """
            ) { [self] json in try await self.startBackgroundTask(json) },
            PiNativeTool(
                name: "list_background_tasks",
                description: "List running, queued and recent background tasks for this assistant.",
                parameters: #"{"type":"object","properties":{"include_finished":{"type":"boolean","description":"Include completed, failed and cancelled tasks (default true)"}}}"#
            ) { [self] json in try await self.listBackgroundTasks(json) },
            PiNativeTool(
                name: "check_background_task",
                description: "Check the detailed progress, tools used and result of a background task by id or title.",
                parameters: #"{"type":"object","properties":{"id":{"type":"string","description":"Task short id or title"}},"required":["id"]}"#
            ) { [self] json in try await self.checkBackgroundTask(json) },
            PiNativeTool(
                name: "cancel_background_task",
                description: "Cancel a running or queued background task by id or title, or pass \"all\" to cancel every active task.",
                parameters: #"{"type":"object","properties":{"id":{"type":"string","description":"Task short id, title, or \"all\""}},"required":["id"]}"#
            ) { [self] json in try await self.cancelBackgroundTask(json) },
        ]
    }

    func startBackgroundTask(_ json: String) throws -> String {
        let args = try ToolArguments(json)
        let title = try args.requiredString("title")
        let prompt = try args.requiredString("prompt")
        let kind = args.string("kind").flatMap(BackgroundTask.Kind.init(rawValue:)) ?? BackgroundTask.inferredKind(from: title + " " + prompt)
        let task = manager.enqueue(
            title: title,
            prompt: prompt,
            kind: kind,
            assistant: assistant,
            conversationID: conversationID,
            originatedByVoice: originatedByVoice(),
            recentHistory: recentHistory(),
            openAppContext: openAppContext(),
            app: app,
            context: context
        )
        let stateNote = task.status == .queued ? "queued behind active workers" : "running in parallel"
        return "[task:\(task.shortID)] Started background task \"\(task.title)\" (id \(task.shortID), \(stateNote)). Confirm briefly to the user that it's running in the background and you'll report back as soon as it finishes."
    }

    func listBackgroundTasks(_ json: String) throws -> String {
        let includeFinished = (try? ToolArguments(json))?.bool("include_finished") ?? true
        let list = manager.tasks(for: assistant.id).filter { includeFinished || $0.status.isActive }
        guard !list.isEmpty else { return includeFinished ? "No background tasks yet." : "No background tasks are currently running." }
        return list.map { "- " + Self.summaryLine($0) }.joined(separator: "\n")
    }

    func checkBackgroundTask(_ json: String) throws -> String {
        let query = try ToolArguments(json).requiredString("id")
        guard let task = manager.find(query, assistantID: assistant.id) else {
            throw ToolError("No background task matching \"\(query)\". Call list_background_tasks to see task ids.")
        }
        var lines = [
            "Task [\(task.shortID)] \"\(task.title)\" (\(task.kind.rawValue))",
            "Status: \(task.status.label) (\(task.elapsedLabel())) — \(task.activityText)",
        ]
        if !task.usedToolNames.isEmpty {
            lines.append("Tools used: \(task.usedToolNames.joined(separator: ", "))")
        }
        if !task.appIDs.isEmpty {
            lines.append("Apps: \(task.appIDs.joined(separator: ", "))")
        }
        if !task.fileIDs.isEmpty {
            lines.append("Files: \(task.fileIDs.joined(separator: ", "))")
        }
        if !task.resultText.isEmpty {
            lines.append("Result:\n\(task.resultText)")
        } else if !task.streamingText.isEmpty {
            lines.append("Progress so far:\n\(task.streamingText.suffix(600))")
        }
        return lines.joined(separator: "\n")
    }

    func cancelBackgroundTask(_ json: String) throws -> String {
        let query = try ToolArguments(json).requiredString("id")
        let cancelled = manager.cancel(matching: query, assistantID: assistant.id)
        guard !cancelled.isEmpty else {
            return "No active background task matching \"\(query)\" to cancel."
        }
        let names = cancelled.map { "\"\($0.title)\" [\($0.shortID)]" }.joined(separator: ", ")
        return "Cancelled \(names)."
    }

    /// Extracts task short IDs from `start_background_task` tool outputs.
    static func ids(inToolOutput output: String) -> [String] {
        guard let match = output.prefixMatch(of: /\[task:([a-z0-9]{4,8})\]/) else { return [] }
        return [String(match.output.1)]
    }
}
