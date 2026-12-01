import Foundation
import Observation

/// One unit of background work running on its own concurrent Pi agent session while the user
/// keeps talking in the foreground conversation.
@MainActor
@Observable
final class BackgroundTask: Identifiable {
    enum Kind: String, Codable, CaseIterable, Sendable {
        case app
        case document
        case research
        case voice
        case general

        var symbol: String {
            switch self {
            case .app: "app.badge"
            case .document: "doc.richtext"
            case .research: "magnifyingglass"
            case .voice: "person.wave.2"
            case .general: "cpu"
            }
        }

        var label: String {
            switch self {
            case .app: "App"
            case .document: "Document"
            case .research: "Research"
            case .voice: "Voice"
            case .general: "Task"
            }
        }

        var activeVerb: String {
            switch self {
            case .app: "Building app…"
            case .document: "Writing document…"
            case .research: "Researching…"
            case .voice: "Cloning voice…"
            case .general: "Working…"
            }
        }
    }

    enum Status: Equatable, Sendable {
        case queued
        case running
        case completed
        case failed(String)
        case cancelled

        var isActive: Bool {
            switch self {
            case .queued, .running: true
            case .completed, .failed, .cancelled: false
            }
        }

        var isFinished: Bool { !isActive }

        var isDeliverable: Bool {
            switch self {
            case .completed, .failed: true
            case .queued, .running, .cancelled: false
            }
        }

        var errorMessage: String? {
            if case .failed(let message) = self { return message }
            return nil
        }

        var label: String {
            switch self {
            case .queued: "Queued"
            case .running: "Running"
            case .completed: "Completed"
            case .failed: "Failed"
            case .cancelled: "Cancelled"
            }
        }
    }

    let id: UUID
    /// Short 6-character handle used by the model (`check_background_task`, `cancel_background_task`).
    let shortID: String
    let assistantID: UUID
    let assistantName: String
    let assistantTint: AssistantTint
    let assistantSymbol: String
    let conversationID: UUID
    let title: String
    let prompt: String
    let kind: Kind
    let createdAt: Date
    let originatedByVoice: Bool
    let wasDetachedFromForeground: Bool
    /// Non-nil when this worker was spawned by a `ScheduledTask`.
    let scheduledTaskID: UUID?
    /// Forces spoken delivery in the assistant's voice when completed (e.g. triggered from a notification deep link).
    let speakOnDelivery: Bool

    var status: Status = .queued
    var startedAt: Date?
    var finishedAt: Date?
    /// Short live status line ("Writing app…", "Searching web…", "Queued…").
    var activityText: String = "Queued…"
    /// Live streamed text preview while the worker finishes up.
    var streamingText: String = ""
    /// Final user-facing summary produced by the worker (or friendly failure note).
    var resultText: String = ""
    /// Tools invoked by this worker, in order.
    var tools: [ConversationController.ToolActivity] = []
    /// Compact tool outputs carried onto the delivered message for future follow-ups.
    var toolContext: [String] = []
    /// Generated HTML file IDs produced by this worker.
    var fileIDs: [String] = []
    /// Canvas app short IDs created or updated by this worker.
    var appIDs: [String] = []
    /// Name of a voice cloned and applied during this worker run, if any.
    var clonedVoiceName: String = ""
    /// True once the completed/failed reply has been persisted into its conversation.
    var isDelivered: Bool = false
    /// ID of the persisted `ChatMessage` once saved into its conversation.
    var persistedMessageID: UUID?
    /// True after finishing until the user sees/acknowledges it or it is delivered live in-chat.
    var isUnread: Bool = false
    /// Hidden from the compact bar once dismissed (still visible in the sheet until cleared).
    var isDismissedFromBar: Bool = false

    init(
        title: String,
        prompt: String,
        kind: Kind,
        assistant: Assistant,
        conversationID: UUID,
        originatedByVoice: Bool,
        wasDetachedFromForeground: Bool = false,
        scheduledTaskID: UUID? = nil,
        speakOnDelivery: Bool = false
    ) {
        self.id = UUID()
        self.shortID = Self.makeShortID()
        self.assistantID = assistant.id
        self.assistantName = assistant.name
        self.assistantTint = assistant.tint
        self.assistantSymbol = assistant.symbol
        self.conversationID = conversationID
        self.title = title
        self.prompt = prompt
        self.kind = kind
        self.createdAt = Date()
        self.originatedByVoice = originatedByVoice
        self.wasDetachedFromForeground = wasDetachedFromForeground
        self.scheduledTaskID = scheduledTaskID
        self.speakOnDelivery = speakOnDelivery
    }

    var usedToolNames: [String] {
        var seen = Set<String>()
        var ordered: [String] = []
        for tool in tools where seen.insert(tool.name).inserted {
            ordered.append(tool.name)
        }
        return ordered
    }

    var completionSummaryBadge: String {
        switch status {
        case .queued:
            return "Queued"
        case .running:
            return activityText
        case .completed:
            if !appIDs.isEmpty { return "App ready" }
            if !clonedVoiceName.isEmpty { return "Voice ready" }
            if !fileIDs.isEmpty { return "Document ready" }
            return "Ready"
        case .failed:
            return "Failed"
        case .cancelled:
            return "Cancelled"
        }
    }

    var statusSymbol: String {
        switch status {
        case .queued: "clock"
        case .running: kind.symbol
        case .completed: "checkmark.circle.fill"
        case .failed: "exclamationmark.triangle.fill"
        case .cancelled: "xmark.circle"
        }
    }

    func elapsedSeconds(at now: Date = .now) -> Int {
        let anchor = startedAt ?? createdAt
        let end = finishedAt ?? now
        return max(0, Int(end.timeIntervalSince(anchor)))
    }

    func elapsedLabel(at now: Date = .now) -> String {
        let total = elapsedSeconds(at: now)
        if total < 60 { return "\(total)s" }
        return "\(total / 60)m \(total % 60)s"
    }

    /// Keeps a compact copy of a worker tool result for follow-ups.
    func recordToolContext(name: String, output: String) {
        let compact = output.replacingOccurrences(of: "\n\n", with: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !compact.isEmpty else { return }
        let used = toolContext.reduce(0) { $0 + $1.count }
        guard used < 3_000 else { return }
        toolContext.append("• \(name): \(compact.prefix(min(900, 3_000 - used)))")
    }

    static func makeShortID() -> String {
        let alphabet = Array("abcdefghjkmnpqrstuvwxyz23456789")
        return String((0..<6).map { _ in alphabet.randomElement()! })
    }

    static func preparingLabel(for toolName: String) -> String {
        switch toolName {
        case "create_app": "Writing app…"
        case "update_app": "Updating app…"
        case "read_app": "Reading app…"
        case "revert_app": "Restoring app…"
        case "create_html_file": "Writing document…"
        case "search_voice_clips": "Finding voice clips…"
        case "clone_voice_from_url": "Cloning voice…"
        case "set_assistant_voice": "Updating voice…"
        case "web_search": "Searching web…"
        case "web_fetch": "Reading page…"
        case "image_search": "Finding images…"
        default:
            "Preparing \(prettyToolName(toolName))…"
        }
    }

    static func runningLabel(for toolName: String) -> String {
        switch toolName {
        case "create_app": "Saving app…"
        case "update_app": "Applying edits…"
        case "read_app": "Reading app…"
        case "revert_app": "Restoring app…"
        case "create_html_file": "Saving document…"
        case "search_voice_clips": "Searching voice clips…"
        case "clone_voice_from_url": "Cloning voice on device…"
        case "set_assistant_voice": "Switching voice…"
        case "web_search": "Searching web…"
        case "web_fetch": "Reading page…"
        case "image_search": "Finding images…"
        default:
            "Running \(prettyToolName(toolName))…"
        }
    }

    static func prettyToolName(_ name: String) -> String {
        let base = name.hasPrefix("mcp__") ? (name.split(separator: "__").last.map(String.init) ?? name) : name
        return base.replacingOccurrences(of: "_", with: " ")
    }

    static func inferredKind(from text: String) -> Kind {
        let lower = text.lowercased()
        if lower.contains("clone") && lower.contains("voice") || lower.contains("grab a voice") || lower.contains("voice clip") {
            return .voice
        }
        if lower.contains("app") || lower.contains("tracker") || lower.contains("calculator")
            || lower.contains("game") || lower.contains("timer") || lower.contains("dashboard") {
            return .app
        }
        if lower.contains("report") || lower.contains("itinerary") || lower.contains("document")
            || lower.contains("html") || lower.contains("chart") || lower.contains("table") {
            return .document
        }
        if lower.contains("research") || lower.contains("compare") || lower.contains("find ")
            || lower.contains("look up") || lower.contains("news") {
            return .research
        }
        return .general
    }
}
