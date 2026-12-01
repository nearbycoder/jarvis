import Foundation

// Value types shared between the app and the Pi runtime (mirrors PiRuntime/src/main.ts).

/// A ChatGPT (openai-codex) model exposed by the Pi harness.
struct PiModelInfo: Codable, Hashable, Identifiable, Sendable {
    var id: String
    var name: String
    var contextWindow: Int
    var reasoning: Bool
}

/// A prior conversation turn used to seed a session's context.
struct PiChatMessage: Codable, Hashable, Sendable {
    enum Role: String, Codable, Sendable { case user, assistant }
    var role: Role
    var text: String

    init(role: Role, text: String) {
        self.role = role
        self.text = text
    }
}

/// A remote (Streamable HTTP) MCP server. Its tools are exposed to the agent as
/// `mcp__<name>__<tool>`.
struct MCPServerConfig: Codable, Hashable, Identifiable, Sendable {
    var id: String
    var name: String
    var url: String
    var headers: [String: String]

    init(id: String = UUID().uuidString, name: String, url: String, headers: [String: String] = [:]) {
        self.id = id
        self.name = name
        self.url = url
        self.headers = headers
    }
}

/// A tool implemented in Swift that the agent can call.
struct PiNativeTool: Sendable {
    var name: String
    var description: String
    /// JSON Schema for the arguments (an object schema), as a JSON string.
    var parameters: String
    /// Receives the arguments as a JSON string and returns the tool output text.
    /// Throwing reports the error to the model as a failed tool call.
    var handler: @Sendable (String) async throws -> String

    init(name: String, description: String, parameters: String,
         handler: @escaping @Sendable (String) async throws -> String) {
        self.name = name
        self.description = description
        self.parameters = parameters
        self.handler = handler
    }
}

struct PiSessionConfig: Sendable {
    var id: String
    var systemPrompt: String
    var modelId: String
    /// Reasoning effort: "off", "minimal", "low", "medium", "high", "xhigh" (nil = off).
    var reasoning: String?
    var history: [PiChatMessage]
    var mcpServers: [MCPServerConfig]
    var nativeTools: [PiNativeTool]
    /// Named prompt sections (rendered after the system prompt) that `PiSession.updateSections`
    /// can later replace in place, keeping the transcript and prompt cache.
    var sections: [String: String]

    init(id: String = UUID().uuidString, systemPrompt: String, modelId: String, reasoning: String? = nil,
         history: [PiChatMessage] = [], mcpServers: [MCPServerConfig] = [], nativeTools: [PiNativeTool] = [],
         sections: [String: String] = [:]) {
        self.id = id
        self.systemPrompt = systemPrompt
        self.modelId = modelId
        self.reasoning = reasoning
        self.history = history
        self.mcpServers = mcpServers
        self.nativeTools = nativeTools
        self.sections = sections
    }
}

/// Streamed agent progress for one `PiSession.send` call. The stream finishes after `.agentEnd`.
enum PiEvent: Sendable, Equatable {
    case textDelta(String)
    case thinkingDelta(String)
    case toolPreparing(name: String)
    case toolStarted(id: String, name: String, arguments: String)
    case toolFinished(id: String, name: String, output: String, isError: Bool)
    case messageCompleted(String)
    case agentEnd
    case error(String)
}

enum PiRuntimeError: LocalizedError, Sendable {
    case bundleMissing
    case notStarted
    case startTimedOut
    case webProcessTerminated
    case javaScript(String)
    case invalidResponse(String)
    case sessionClosed

    var errorDescription: String? {
        switch self {
        case .bundleMissing: "The Pi runtime bundle is missing from the app."
        case .notStarted: "The Pi runtime is not running."
        case .startTimedOut: "The Pi runtime did not start in time."
        case .webProcessTerminated: "The Pi runtime stopped unexpectedly. It will restart on the next request."
        case .javaScript(let message): message
        case .invalidResponse(let message): "Unexpected response from the Pi runtime: \(message)"
        case .sessionClosed: "This conversation session is closed."
        }
    }
}

// MARK: - Decoding bridge payloads

extension PiEvent {
    /// Decodes `{type: ..., ...}` objects posted by the JS runtime.
    init?(bridge dict: [String: Any]) {
        guard let type = dict["type"] as? String else { return nil }
        func str(_ key: String) -> String { dict[key] as? String ?? "" }
        switch type {
        case "textDelta": self = .textDelta(str("delta"))
        case "thinkingDelta": self = .thinkingDelta(str("delta"))
        case "toolPreparing": self = .toolPreparing(name: str("name"))
        case "toolStarted": self = .toolStarted(id: str("id"), name: str("name"), arguments: str("arguments"))
        case "toolFinished":
            self = .toolFinished(id: str("id"), name: str("name"), output: str("output"),
                                 isError: (dict["isError"] as? Bool) ?? false)
        case "messageCompleted": self = .messageCompleted(str("text"))
        case "agentEnd": self = .agentEnd
        case "error": self = .error(str("message"))
        default: return nil
        }
    }
}

extension PiSessionConfig {
    /// JSON-object form passed to `jarvis.createSession`.
    func bridgeObject() -> [String: Any] {
        var obj: [String: Any] = [
            "id": id,
            "systemPrompt": systemPrompt,
            "modelId": modelId,
            "history": history.map { ["role": $0.role.rawValue, "text": $0.text] },
            "sections": sections,
            "mcpServers": mcpServers.map { $0.bridgeObject() },
            "nativeTools": nativeTools.map { tool -> [String: Any] in
                let schema = (try? JSONSerialization.jsonObject(with: Data(tool.parameters.utf8))) as? [String: Any]
                return [
                    "name": tool.name,
                    "description": tool.description,
                    "parameters": schema ?? ["type": "object", "properties": [String: Any]()],
                ]
            },
        ]
        if let reasoning { obj["reasoning"] = reasoning }
        return obj
    }
}

extension MCPServerConfig {
    func bridgeObject() -> [String: Any] {
        ["id": id, "name": name, "url": url, "headers": headers]
    }
}
