import Foundation
import SwiftData
import SwiftUI

// MARK: - Assistant

@Model
final class Assistant {
    var id: UUID = UUID()
    var name: String = "Assistant"
    var systemPrompt: String = ""
    var greeting: String = ""
    /// `VoiceProfile.id` of the voice this assistant speaks with.
    var voiceID: UUID?
    /// Pi / openai-codex model id. Empty = use the app default.
    var modelId: String = ""
    /// "minimal" | "low" | "medium" | "high"
    var reasoningEffort: String = "low"
    var symbol: String = "sparkles"
    var tintName: String = AssistantTint.blue.rawValue
    var mcpServerIDs: [UUID] = []
    var nativeToolsEnabled: Bool = true
    var createdAt: Date = Date()
    var sortOrder: Int = 0
    /// Persistent memory for this assistant (facts it remembers across conversations).
    var memoryEnabled: Bool = true
    /// `Skill.id`s this assistant can use.
    var skillIDs: [UUID] = []

    @Relationship(deleteRule: .cascade, inverse: \Conversation.assistant)
    var conversations: [Conversation] = []

    @Relationship(deleteRule: .cascade, inverse: \MemoryItem.assistant)
    var memories: [MemoryItem] = []

    init(name: String, systemPrompt: String, greeting: String = "", voiceID: UUID? = nil,
         modelId: String = "", reasoningEffort: String = "low", symbol: String = "sparkles",
         tint: AssistantTint = .blue, sortOrder: Int = 0) {
        self.id = UUID()
        self.name = name
        self.systemPrompt = systemPrompt
        self.greeting = greeting
        self.voiceID = voiceID
        self.modelId = modelId
        self.reasoningEffort = reasoningEffort
        self.symbol = symbol
        self.tintName = tint.rawValue
        self.sortOrder = sortOrder
        self.createdAt = Date()
    }

    var tint: AssistantTint {
        get { AssistantTint(rawValue: tintName) ?? .blue }
        set { tintName = newValue.rawValue }
    }

    var latestConversation: Conversation? {
        conversations.newest(by: \.updatedAt)
    }
}

enum ReasoningEffort: String, CaseIterable, Identifiable {
    case minimal, low, medium, high
    var id: String { rawValue }
    var label: String { rawValue.capitalized }
}

// MARK: - Voice

@Model
final class VoiceProfile {
    var id: UUID = UUID()
    var name: String = "Voice"
    /// ISO 639-1 code ("en", "de", …)
    var language: String = "en"
    var transcript: String = ""
    /// JSON-encoded `ReverbKit.ReverbVoice` (codec codes of the reference clip).
    var voiceData: Data = Data()
    var isPreset: Bool = false
    /// Stable preset key (e.g. "en_male_narrator_1"), nil for custom voices.
    var presetKey: String?
    var durationSeconds: Double = 0
    /// Optional reference clip (24 kHz mono WAV) kept for previewing custom voices.
    var referenceAudioFile: String?
    var createdAt: Date = Date()

    init(name: String, language: String, transcript: String, voiceData: Data,
         isPreset: Bool, presetKey: String? = nil, durationSeconds: Double = 0,
         referenceAudioFile: String? = nil) {
        self.id = UUID()
        self.name = name
        self.language = language
        self.transcript = transcript
        self.voiceData = voiceData
        self.isPreset = isPreset
        self.presetKey = presetKey
        self.durationSeconds = durationSeconds
        self.referenceAudioFile = referenceAudioFile
        self.createdAt = Date()
    }

    var languageDisplayName: String {
        Locale.current.localizedString(forLanguageCode: language)?.capitalized ?? language.uppercased()
    }

    var flag: String { VoiceLanguage(rawValue: language)?.flag ?? "🌐" }
}

enum VoiceLanguage: String, CaseIterable, Identifiable {
    case en, de, es, fr, it, pl, pt
    var id: String { rawValue }
    var name: String { Locale.current.localizedString(forLanguageCode: rawValue)?.capitalized ?? rawValue }
    var flag: String {
        switch self {
        case .en: "🇺🇸"
        case .de: "🇩🇪"
        case .es: "🇪🇸"
        case .fr: "🇫🇷"
        case .it: "🇮🇹"
        case .pl: "🇵🇱"
        case .pt: "🇵🇹"
        }
    }
}

// MARK: - Conversations

@Model
final class Conversation {
    var id: UUID = UUID()
    var title: String = "New conversation"
    var createdAt: Date = Date()
    var updatedAt: Date = Date()
    var assistant: Assistant?

    @Relationship(deleteRule: .cascade, inverse: \ChatMessage.conversation)
    var messages: [ChatMessage] = []

    init(assistant: Assistant?, title: String = "New conversation") {
        self.id = UUID()
        self.assistant = assistant
        self.title = title
        self.createdAt = Date()
        self.updatedAt = Date()
    }

    /// Oldest first. Each `createdAt` is read once: a model attribute read is far costlier than a
    /// comparison, and sorting on the attribute directly reads two per comparison.
    var orderedMessages: [ChatMessage] {
        messages.map { (date: $0.createdAt, message: $0) }.sorted { $0.date < $1.date }.map(\.message)
    }

    /// The newest message, fetched as a single row so asking for it never loads the whole conversation.
    var latestMessage: ChatMessage? {
        guard let modelContext else { return messages.newest(by: \.createdAt) }
        do { return try modelContext.fetch(ChatMessage.latest(in: id)).first }
        catch { return messages.newest(by: \.createdAt) }
    }
}

extension Sequence {
    /// The element with the greatest `date` (the first one on ties, like `max(by:)`), reading the
    /// date once per element instead of twice per comparison.
    func newest(by date: (Element) -> Date) -> Element? {
        var best: (element: Element, date: Date)?
        for element in self {
            let candidate = date(element)
            if let current = best, candidate <= current.date { continue }
            best = (element, candidate)
        }
        return best?.element
    }
}

@Model
final class ChatMessage {
    var id: UUID = UUID()
    /// "user" | "assistant"
    var role: String = "user"
    var text: String = ""
    /// Human readable names of tools used while producing this message.
    var toolCalls: [String] = []
    var isError: Bool = false
    var createdAt: Date = Date()
    var conversation: Conversation?
    /// Compact record of tool results behind this reply, so a rebuilt session can still answer
    /// follow-ups about them ("tell me more about the second one").
    var toolContext: String = ""
    /// The user cut this reply off (spoken or typed barge-in).
    var wasInterrupted: Bool = false
    /// `GeneratedFiles` ids of documents the assistant made in this reply.
    var fileIDs: [String] = []
    /// `CanvasApp.shortID`s of apps the assistant created or changed in this reply.
    var appIDs: [String] = []
    /// Hidden context sent to the agent with this request (e.g. which app the user is looking at).
    var contextNote: String = ""
    /// Short label for that context, shown on the request ("Budget app").
    var contextLabel: String = ""
    /// Title of the background task that produced this assistant reply, if any.
    var backgroundTaskTitle: String = ""
    /// An article or link shared to the assistant with this request (share sheet).
    var attachmentTitle: String = ""
    var attachmentURL: String = ""
    var attachmentText: String = ""

    init(role: String, text: String, toolCalls: [String] = [], isError: Bool = false) {
        self.id = UUID()
        self.role = role
        self.text = text
        self.toolCalls = toolCalls
        self.isError = isError
        self.createdAt = Date()
    }

    var isUser: Bool { role == "user" }

    static func latest(in conversationID: UUID) -> FetchDescriptor<ChatMessage> {
        var descriptor = FetchDescriptor<ChatMessage>(predicate: #Predicate { $0.conversation?.id == conversationID },
                                                      sortBy: [SortDescriptor(\.createdAt, order: .reverse)])
        descriptor.fetchLimit = 1
        return descriptor
    }

    var hasAttachment: Bool { !attachmentURL.isEmpty || !attachmentText.isEmpty }

    /// What the agent sees: the request plus any shared article (page text capped at `articleLimit`).
    func agentText(articleLimit: Int) -> String {
        let base = contextNote.isEmpty ? text : "\(contextNote)\n\n\(text)"
        guard hasAttachment else { return base }
        var block = "<shared_article"
        if !attachmentTitle.isEmpty { block += " title=\"\(attachmentTitle.replacingOccurrences(of: "\"", with: "'"))\"" }
        if !attachmentURL.isEmpty { block += " url=\"\(attachmentURL)\"" }
        block += ">"
        let body = attachmentText.trimmingCharacters(in: .whitespacesAndNewlines)
        if body.isEmpty {
            block += "\n(Only the link was shared. Use web_fetch to read it.)"
        } else if body.count > articleLimit {
            block += "\n" + body.prefix(articleLimit) + "\n[… article truncated; use web_fetch on the url for the rest]"
        } else {
            block += "\n" + body
        }
        block += "\n</shared_article>"
        return "\(base)\n\n\(block)"
    }
}

// MARK: - MCP

@Model
final class MCPServer {
    var id: UUID = UUID()
    var name: String = "MCP Server"
    var url: String = ""
    /// JSON object of extra HTTP headers (e.g. Authorization).
    var headersJSON: String = "{}"
    var enabled: Bool = true
    var createdAt: Date = Date()
    /// Names of the headers stored for this server (values live in the Keychain).
    var headerNames: [String] = []
    /// Authenticates with OAuth (tokens in the Keychain, refreshed automatically).
    var usesOAuth: Bool = false
    /// Gallery entry this server was added from, if any.
    var catalogID: String?
    var symbol: String = "server.rack"
    var summary: String = ""

    var catalogEntry: MCPCatalogEntry? { catalogID.flatMap(MCPCatalog.entry(id:)) }

    init(name: String, url: String, headers: [String: String] = [:], enabled: Bool = true) {
        self.id = UUID()
        self.name = name
        self.url = url
        self.enabled = enabled
        self.createdAt = Date()
        self.headers = headers
    }

    var headers: [String: String] {
        get {
            guard let data = headersJSON.data(using: .utf8),
                  let dict = try? JSONDecoder().decode([String: String].self, from: data) else { return [:] }
            return dict
        }
        set {
            let data = (try? JSONEncoder().encode(newValue)) ?? Data("{}".utf8)
            headersJSON = String(decoding: data, as: UTF8.self)
        }
    }
}

// MARK: - Memory

/// One remembered fact, owned by an assistant (each assistant has its own memory).
@Model
final class MemoryItem {
    var id: UUID = UUID()
    var text: String = ""
    /// "agent" (saved by the assistant via the remember tool) or "user" (added in the editor).
    var source: String = "agent"
    var createdAt: Date = Date()
    var updatedAt: Date = Date()
    var assistant: Assistant?

    init(text: String, source: String = "agent", assistant: Assistant? = nil) {
        self.id = UUID()
        self.text = text
        self.source = source
        self.createdAt = Date()
        self.updatedAt = Date()
        self.assistant = assistant
    }

    /// Short handle the model uses to update/forget a memory.
    var shortID: String { String(id.uuidString.prefix(6)).lowercased() }
}

// MARK: - Skills

/// A reusable procedure in the Agent Skills format (SKILL.md): a name + description the model
/// sees up front, and instructions it loads on demand. Created by the assistant, by the user,
/// or installed from skills.sh.
@Model
final class Skill {
    var id: UUID = UUID()
    /// Slug, e.g. "morning-briefing".
    var name: String = ""
    /// When to use the skill (the frontmatter `description`).
    var summary: String = ""
    /// Markdown body of SKILL.md (without frontmatter).
    var instructions: String = ""
    /// "assistant" | "user" | "skills.sh"
    var origin: String = "user"
    /// skills.sh id, e.g. "anthropics/skills/pdf".
    var sourceID: String?
    var installs: Int = 0
    /// Other files bundled with the skill (`[path: contents]` JSON), e.g. reference docs.
    @Attribute(.externalStorage) var filesData: Data?
    var createdAt: Date = Date()
    var updatedAt: Date = Date()

    init(name: String, summary: String, instructions: String, origin: String) {
        self.id = UUID()
        self.name = name
        self.summary = summary
        self.instructions = instructions
        self.origin = origin
        self.createdAt = Date()
        self.updatedAt = Date()
    }

    var files: [String: String] {
        get { filesData.flatMap { try? JSONDecoder().decode([String: String].self, from: $0) } ?? [:] }
        set { filesData = newValue.isEmpty ? nil : try? JSONEncoder().encode(newValue) }
    }

    var originLabel: String {
        switch origin {
        case "assistant": "Created by assistant"
        case "skills.sh": "skills.sh"
        default: "Created by you"
        }
    }

    /// The full SKILL.md (frontmatter + body), for export and sharing.
    var markdown: String {
        func yaml(_ value: String) -> String {
            let flat = value.replacingOccurrences(of: "\n", with: " ")
            return "\"" + flat.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
        }
        return "---\nname: \(name)\ndescription: \(yaml(summary))\n---\n\n\(instructions)\n"
    }
}
