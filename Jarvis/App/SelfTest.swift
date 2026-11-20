#if DEBUG
import Foundation
import ReverbKit
import SwiftData

/// End-to-end self test of the on-device stack, run with the `-JarvisSelfTest` launch argument
/// (Debug builds only). Results are written to `Documents/selftest.json` and the console.
///
/// Stages: Pi harness boot + model catalog, a full Pi agent turn against a mock Codex backend
/// (`-JarvisSelfTestMock http://host:port`, optional) including a native tool round trip and an
/// MCP tool call, Reverb download + synthesis, Whisper download + transcription of that speech,
/// and voice cloning from the synthesized clip.
@MainActor
enum SelfTest {
    struct Stage: Codable {
        var name: String
        var ok: Bool
        var detail: String
        var seconds: Double
    }

    static var isRequested: Bool { ProcessInfo.processInfo.arguments.contains("-JarvisSelfTest") }

    private static func argument(after flag: String) -> String? {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
        return args[i + 1]
    }

    static func run(app: AppModel, context: ModelContext) async {
        var stages: [Stage] = []
        func record(_ name: String, _ body: () async throws -> String) async {
            let start = Date()
            do {
                let detail = try await body()
                stages.append(Stage(name: name, ok: true, detail: detail, seconds: Date().timeIntervalSince(start)))
            } catch {
                stages.append(Stage(name: name, ok: false, detail: "\(error)", seconds: Date().timeIntervalSince(start)))
            }
            print("SELFTEST \(stages.last!.ok ? "PASS" : "FAIL") \(name): \(stages.last!.detail)")
            write(stages, done: false)
        }

        // 0. ChatGPT device-code login request (real OpenAI endpoint; no approval needed).
        await record("auth.deviceCode") {
            let code = try await OAuthClient.requestDeviceCode()
            guard !code.userCode.isEmpty else { throw SelfTestError("empty user code") }
            return "user code issued (\(code.userCode.count) chars), poll every \(Int(code.interval))s"
        }

        // 1. Pi harness inside the app's hidden WKWebView.
        await record("pi.start+models") {
            try await app.ensurePi()
            let models = try await app.pi.availableModels()
            guard !models.isEmpty else { throw SelfTestError("no models") }
            return "\(models.count) models: " + models.prefix(4).map(\.id).joined(separator: ", ")
        }

        // 2. Full agent turns against a mock Codex backend + mock MCP server.
        if let mock = argument(after: "-JarvisSelfTestMock") {
            let runtime = PiRuntime(credentials: { fakeJWT },
                                    options: .init(baseURLOverride: URL(string: mock + "/backend-api")))
            runtime.reattachIfNeeded()
            let mcpURL = argument(after: "-JarvisSelfTestMCP")
            let servers = mcpURL.map { [MCPServerConfig(id: "mock", name: "mock_math", url: $0, headers: [:])] } ?? []
            await record("pi.mcp.probe") {
                guard let server = servers.first else { return "skipped (no -JarvisSelfTestMCP)" }
                let tools = try await runtime.probeMCPServer(server)
                guard tools.contains("add") else { throw SelfTestError("tools: \(tools)") }
                return "tools: \(tools)"
            }
            var session: PiSession?
            await record("pi.session") {
                try await runtime.start()
                let s = try await runtime.makeSession(PiSessionConfig(
                    id: "selftest", systemPrompt: "You are a test.", modelId: "gpt-6.2-sol", reasoning: "low",
                    history: [PiChatMessage(role: .user, text: "hi"), PiChatMessage(role: .assistant, text: "hello")],
                    mcpServers: servers, nativeTools: NativeTools.builtIn()))
                session = s
                return "tools: \(s.toolNames.joined(separator: ", ")) warnings: \(s.warnings)"
            }
            for (label, prompt) in [("pi.turn.text", "Say hello"), ("pi.turn.nativeTool", "What time is it?"),
                                    ("pi.turn.mcpTool", "Use mcp to add numbers")] {
                await record(label) {
                    guard let session else { throw SelfTestError("no session") }
                    var text = "", tools: [String] = []
                    for try await event in session.send(prompt) {
                        switch event {
                        case .textDelta(let d): text += d
                        case .toolFinished(_, let name, let output, let isError):
                            tools.append("\(name)\(isError ? "!" : "")=\(output.prefix(60))")
                        case .error(let message): throw SelfTestError(message)
                        default: break
                        }
                    }
                    guard !text.isEmpty else { throw SelfTestError("no text") }
                    return "text=\(text.prefix(140)) tools=\(tools)"
                }
            }
            session?.close()
            runtime.shutdown()

            // MCP auth: OAuth discovery/registration/refresh + header auth against the mock.
            if let mcpBase = mcpURL.flatMap(URL.init(string:)).map(MCPOAuth.origin(of:)) {
                let authURL = mcpBase.appending(path: "mcp-auth")
                var challenge = MCPOAuth.Challenge()
                await record("mcp.oauth.detect") {
                    guard case .needsAuth(let c) = await MCPService.preflight(url: authURL, headers: [:]) else {
                        throw SelfTestError("expected 401 challenge")
                    }
                    challenge = c
                    return "resource_metadata=\(c.resourceMetadataURL?.absoluteString ?? "nil") scope=\(c.scope ?? "nil")"
                }
                var registration: MCPOAuth.Registration?
                await record("mcp.oauth.register") {
                    let r = try await MCPOAuth.register(serverURL: authURL, challenge: challenge)
                    registration = r
                    return "client \(r.clientID), token endpoint \(r.tokenEndpoint.path()), resource \(r.resource)"
                }
                await record("mcp.oauth.refresh+tools") {
                    guard let registration else { throw SelfTestError("no registration") }
                    let server = MCPServer(name: "oauth_math", url: authURL.absoluteString)
                    server.usesOAuth = true
                    guard await app.mcp.check(server) == .needsSignIn else { throw SelfTestError("expected needsSignIn before tokens") }
                    app.mcp.installOAuthForTesting(registration, tokens: .init(accessToken: "stale", refreshToken: "r1",
                                                                               expiresAt: Date().addingTimeInterval(-5)), for: server)
                    let status = await app.mcp.check(server)
                    guard case .connected(let n) = status else { throw SelfTestError("status \(status)") }
                    let config = await app.mcp.resolvedConfig(for: server)
                    guard config.headers["Authorization"] == "Bearer good-token" else { throw SelfTestError("headers \(config.headers)") }

                    // The refreshed bearer reaches Pi's MCP connection during an agent turn.
                    let agentRuntime = PiRuntime(credentials: { fakeJWT },
                                                 options: .init(baseURLOverride: URL(string: mock + "/backend-api")))
                    agentRuntime.reattachIfNeeded()
                    defer { agentRuntime.shutdown() }
                    try await agentRuntime.start()
                    let s = try await agentRuntime.makeSession(PiSessionConfig(
                        id: "selftest-oauth", systemPrompt: "test", modelId: "gpt-6.2-sol", reasoning: nil, history: [],
                        mcpServers: [config], nativeTools: []))
                    var toolOutput = ""
                    for try await event in s.send("Use mcp to add numbers") {
                        if case .toolFinished(_, let name, let output, _) = event { toolOutput = "\(name)=\(output)" }
                        if case .error(let m) = event { throw SelfTestError(m) }
                    }
                    s.close()
                    app.mcp.forget(server)
                    guard toolOutput.contains("sum=42") else { throw SelfTestError("tool: \(toolOutput) warnings: \(s.warnings)") }
                    return "refreshed → connected (\(n) tools); agent tool via OAuth: \(toolOutput)"
                }
                await record("mcp.headers.keychain") {
                    let server = MCPServer(name: "key_math", url: mcpBase.appending(path: "mcp-key").absoluteString)
                    guard await app.mcp.check(server) != .connected(toolCount: 2) else { throw SelfTestError("connected without key") }
                    app.mcp.setHeaders(["X-API-Key": "secret-key"], for: server)
                    let status = await app.mcp.check(server)
                    defer { app.mcp.forget(server) }
                    guard case .connected = status else { throw SelfTestError("status \(status)") }
                    guard server.headers.isEmpty, server.headerNames == ["X-API-Key"] else {
                        throw SelfTestError("header storage: names \(server.headerNames) model \(server.headers)")
                    }
                    return "connected with header from Keychain; model stores names only \(server.headerNames)"
                }
            }
        }

        // Memory + skills through a real agent loop (mock model), against a temporary assistant.
        if let mock = argument(after: "-JarvisSelfTestMock") {
            let assistant = Assistant(name: "SelfTest", systemPrompt: "You are a test assistant.")
            context.insert(assistant)
            try? context.save()
            defer {
                let ids = Set(assistant.skillIDs)
                for skill in (try? context.fetch(FetchDescriptor<Skill>())) ?? [] where ids.contains(skill.id) { context.delete(skill) }
                context.delete(assistant)
                try? context.save()
            }
            let runtime = PiRuntime(credentials: { fakeJWT }, options: .init(baseURLOverride: URL(string: mock + "/backend-api")))
            runtime.reattachIfNeeded()
            defer { runtime.shutdown() }
            func turn(_ prompt: String) async throws -> (text: String, tools: [String]) {
                let toolbox = AssistantToolbox(assistant: assistant, context: context)
                try await runtime.start()
                let session = try await runtime.makeSession(PiSessionConfig(
                    id: "selftest-mem-\(UUID().uuidString.prefix(6))", systemPrompt: assistant.systemPrompt + toolbox.promptSections,
                    modelId: "gpt-6.2-sol", reasoning: nil, history: [], mcpServers: [], nativeTools: toolbox.tools()))
                defer { session.close() }
                var text = "", tools: [String] = []
                for try await event in session.send(prompt) {
                    switch event {
                    case .textDelta(let d): text += d
                    case .toolFinished(_, let name, let output, let isError): tools.append("\(name)\(isError ? "!" : "")=\(output.prefix(90))")
                    case .error(let m): throw SelfTestError(m)
                    default: break
                    }
                }
                return (text, tools)
            }
            await record("memory.remember") {
                let r = try await turn("Please remember my favorite airline")
                guard assistant.memories.contains(where: { $0.text.contains("TAP Air Portugal") }) else { throw SelfTestError("not saved: \(r.tools)") }
                return "tools=\(r.tools)"
            }
            await record("memory.inPrompt+skills") {
                let r = try await turn("What do you know about me?")
                guard r.text.contains("TAP Air Portugal") else { throw SelfTestError("prompt lacked memory: \(r.text.prefix(200))") }
                return r.text.prefix(200).description
            }
            await record("skills.create") {
                let r = try await turn("Make a skill for trip prep")
                let skill = (try? context.fetch(FetchDescriptor<Skill>()))?.first { $0.name == "trip-prep" }
                guard let skill, assistant.skillIDs.contains(skill.id), skill.origin == "assistant" else { throw SelfTestError("not created: \(r.tools)") }
                return "created \(skill.name): \(skill.summary)"
            }
            await record("skills.load+listed") {
                let listed = try await turn("What do you know about me?")
                guard listed.text.contains("trip-prep: Use when the user is preparing for a trip.") else { throw SelfTestError("not listed: \(listed.text.prefix(200))") }
                let r = try await turn("Use trip prep")
                guard r.tools.first?.hasPrefix("load_skill=# Skill: trip-prep") == true else { throw SelfTestError("load: \(r.tools)") }
                return "listed in prompt; load_skill → \(r.tools.first ?? "")"
            }
            await record("skills.sh.find+install") {
                let found = try await turn("Look for skills about PDFs")
                guard found.tools.first?.contains("anthropics/skills/pdf") == true else { throw SelfTestError("find: \(found.tools)") }
                let installed = try await turn("Install the pdf skill")
                let skill = (try? context.fetch(FetchDescriptor<Skill>()))?.first { $0.sourceID == "anthropics/skills/pdf" }
                guard let skill, assistant.skillIDs.contains(skill.id), skill.instructions.count > 500 else { throw SelfTestError("install: \(installed.tools)") }
                return "installed \(skill.name) (\(skill.instructions.count) chars, \(skill.files.count) files: \(skill.files.keys.sorted().prefix(3)))"
            }
        }

        // MCP gallery: every no-sign-in server connects and lists tools; OAuth servers challenge.
        await record("mcp.gallery.open") {
            var lines: [String] = [], failures: [String] = []
            for entry in MCPCatalog.entries where entry.auth == .none
                || { if case .token(let spec) = entry.auth { return spec.optional } else { return false } }() {
                let server = MCPServer(name: entry.name, url: entry.url)
                let status = await app.mcp.check(server)
                if case .connected(let n) = status { lines.append("\(entry.id):\(n)") } else { failures.append("\(entry.id):\(status)") }
            }
            guard failures.isEmpty else { throw SelfTestError("failed \(failures) ok \(lines)") }
            return lines.joined(separator: " ")
        }
        await record("mcp.gallery.oauth") {
            var lines: [String] = [], failures: [String] = []
            for entry in MCPCatalog.entries where entry.auth == .oauth {
                guard let url = URL(string: entry.url) else { continue }
                if case .needsAuth(let c) = await MCPService.preflight(url: url, headers: [:]) {
                    lines.append(c.resourceMetadataURL == nil ? "\(entry.id)(no-prm)" : entry.id)
                } else { failures.append(entry.id) }
            }
            guard failures.isEmpty else { throw SelfTestError("no challenge from \(failures)") }
            return "\(lines.count) challenge: " + lines.joined(separator: " ")
        }
        await record("mcp.oauth.realRegistration") {
            let url = URL(string: "https://mcp.linear.app/mcp")!
            guard case .needsAuth(let c) = await MCPService.preflight(url: url, headers: [:]) else { throw SelfTestError("no challenge") }
            let r = try await MCPOAuth.register(serverURL: url, challenge: c)
            return "Linear: client registered, authorize \(r.authorizationEndpoint.host() ?? "?"), scope \(r.scope ?? "-")"
        }

        // 3. Reverb: download + synthesize with a preset voice.
        let phrase = "Good morning. The weather in Lisbon is sunny, with a high of twenty four degrees."
        var speech: [Float] = []
        await record("reverb.download") {
            let voices = app.voices
            if !voices.isReverbActive {
                voices.download()
                while true {
                    try await Task.sleep(for: .seconds(1))
                    switch voices.modelState {
                    case .ready: return "ready"
                    case .failed(let m): throw SelfTestError(m)
                    default: continue
                    }
                }
            }
            return "already installed"
        }
        let voice = try? ReverbResources.presetVoice(named: "en_female_narrator")
        await record("reverb.synthesize") {
            guard let voice else { throw SelfTestError("preset voice missing") }
            let start = Date()
            speech = await app.voices.synthesize(phrase, voice: voice, language: "en")
            let seconds = Double(speech.count) / Reverb.sampleRate
            let peak = speech.map(abs).max() ?? 0
            guard seconds > 2, peak > 0.02 else { throw SelfTestError("audio \(seconds)s peak \(peak)") }
            let url = URL.documentsDirectory.appending(path: "selftest-reverb.wav")
            try ReverbAudio.writeWAV(speech, to: url)
            return String(format: "%.2fs audio in %.2fs (RTF %.2f), peak %.2f", seconds,
                          Date().timeIntervalSince(start), Date().timeIntervalSince(start) / seconds, peak)
        }

        // 4. Whisper: download + transcribe the synthesized speech.
        await record("whisper.transcribe") {
            guard !speech.isEmpty else { throw SelfTestError("no speech from previous stage") }
            app.speech.selectedVariant = "openai_whisper-base"
            await app.speech.prepare()
            guard app.speech.isReady else { throw SelfTestError("whisper state \(app.speech.modelState)") }
            let audio16k = try ReverbAudio.resample(speech, from: Reverb.sampleRate, to: 16_000)
            let text = try await app.speech.transcribe(audio16k)
            let lower = text.lowercased()
            guard lower.contains("lisbon") || lower.contains("weather") else { throw SelfTestError("heard: \(text)") }
            return "heard: \(text)"
        }

        // 5. Cloning: encode the synthesized clip and speak with the clone.
        await record("reverb.clone") {
            guard !speech.isEmpty else { throw SelfTestError("no speech") }
            let clone = try await app.voices.cloneVoice(name: "SelfTest Clone", samples: speech,
                                                        sampleRate: Reverb.sampleRate, transcript: phrase, language: "en")
            let out = await app.voices.synthesize("This is my cloned voice speaking.", voice: clone, language: "en")
            guard Double(out.count) / Reverb.sampleRate > 1 else { throw SelfTestError("clone audio too short") }
            try ReverbAudio.writeWAV(out, to: URL.documentsDirectory.appending(path: "selftest-clone.wav"))
            return "clone frames \(clone.frames), output \(String(format: "%.2f", Double(out.count) / Reverb.sampleRate))s"
        }

        write(stages, done: true)
        print("SELFTEST DONE \(stages.filter(\.ok).count)/\(stages.count) passed")
    }

    private static func write(_ stages: [Stage], done: Bool) {
        struct Report: Codable { var done: Bool; var stages: [Stage] }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(Report(done: done, stages: stages)) {
            try? data.write(to: URL.documentsDirectory.appending(path: "selftest.json"))
        }
    }

    /// Unsigned JWT carrying the ChatGPT account claim the Codex provider expects (mock backend only).
    private nonisolated static let fakeJWT: String = {
        func b64(_ s: String) -> String {
            Data(s.utf8).base64EncodedString().replacingOccurrences(of: "=", with: "")
                .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
        }
        let payload = #"{"https://api.openai.com/auth":{"chatgpt_account_id":"acct_selftest"},"exp":4102444800}"#
        return b64(#"{"alg":"none","typ":"JWT"}"#) + "." + b64(payload) + ".sig"
    }()
}

struct SelfTestError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}
#endif
