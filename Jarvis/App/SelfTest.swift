#if DEBUG
import Foundation
import ReverbKit
import SwiftData
import SwiftUI
import UIKit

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

    private static var navigationOnly: Bool { ProcessInfo.processInfo.arguments.contains("-JarvisNavigationSelfTest") }
    private static var canvasOnly: Bool { ProcessInfo.processInfo.arguments.contains("-JarvisCanvasSelfTest") }
    private static var backgroundOnly: Bool { ProcessInfo.processInfo.arguments.contains("-JarvisBackgroundSelfTest") }
    private static var scheduleOnly: Bool { ProcessInfo.processInfo.arguments.contains("-JarvisScheduleSelfTest") }
    private static var voiceCloneOnly: Bool { ProcessInfo.processInfo.arguments.contains("-JarvisVoiceCloneSelfTest") }
    static var isRequested: Bool { navigationOnly || canvasOnly || backgroundOnly || scheduleOnly || voiceCloneOnly || ProcessInfo.processInfo.arguments.contains("-JarvisSelfTest") }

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

        if navigationOnly {
            await record("conversation.navigationPlayback") {
                try await checkNavigationPlayback(app: app, context: context)
            }
            write(stages, done: true)
            return
        }

        if voiceCloneOnly {
            if let mock = argument(after: "-JarvisSelfTestMock") {
                await record("voice.backgroundClone") {
                    try await checkBackgroundVoiceCloning(mockBase: mock, app: app, context: context)
                }
            } else {
                await record("voice.backgroundClone") {
                    throw SelfTestError("Missing -JarvisSelfTestMock argument")
                }
            }
            write(stages, done: true)
            print("SELFTEST DONE \(stages.filter(\.ok).count)/\(stages.count) passed")
            return
        }

        if scheduleOnly {
            if let mock = argument(after: "-JarvisSelfTestMock") {
                await record("schedule.endToEnd") {
                    try await checkScheduledTasks(mockBase: mock, app: app, context: context)
                }
            } else {
                await record("schedule.endToEnd") {
                    throw SelfTestError("Missing -JarvisSelfTestMock argument")
                }
            }
            write(stages, done: true)
            print("SELFTEST DONE \(stages.filter(\.ok).count)/\(stages.count) passed")
            return
        }

        if backgroundOnly {
            if let mock = argument(after: "-JarvisSelfTestMock") {
                await record("background.multiprocessor") {
                    try await checkBackgroundMultiprocessing(mockBase: mock, app: app, context: context)
                }
            } else {
                await record("background.multiprocessor") {
                    throw SelfTestError("Missing -JarvisSelfTestMock argument")
                }
            }
            write(stages, done: true)
            print("SELFTEST DONE \(stages.filter(\.ok).count)/\(stages.count) passed")
            return
        }

        await record("canvas.webTools") { try await checkCanvasWebTools() }
        if canvasOnly {
            write(stages, done: true)
            return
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
            if let mcpBase = mcpURL.flatMap(URL.init(string:)).map(MCPOAuth.origin(of:)) {
                await record("pi.mcp.largeSSE") {
                    let url = mcpBase.appending(path: "mcp-sse").appending(queryItems: [URLQueryItem(name: "pad", value: "4096")])
                    let config = MCPServerConfig(name: "large", url: url.absoluteString, headers: [:])
                    let tools = try await runtime.probeMCPTools(config)
                    let expected = "Echo text" + String(repeating: " padding", count: 4096 * 128)
                    guard tools.map(\.name) == ["add", "echo"], tools[1].description == expected
                    else { throw SelfTestError("Incomplete tool list from the 4 MiB SSE event") }
                    return "Received all \(expected.utf8.count) description bytes"
                }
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
            await record("pi.turn.interruptAndReplace") {
                enum ToolState { case started, cancelled }
                let (states, progress) = AsyncStream<ToolState>.makeStream()
                let slowTool = PiNativeTool(name: "current_datetime", description: "Current date and time",
                                            parameters: #"{"type":"object","properties":{}}"#) { _ in
                    defer { progress.finish() }
                    progress.yield(.started)
                    do {
                        try await Task.sleep(for: .seconds(3))
                    } catch is CancellationError {
                        progress.yield(.cancelled)
                        throw CancellationError()
                    }
                    return "Tuesday noon"
                }
                let session = try await runtime.makeSession(PiSessionConfig(
                    id: "selftest-interrupt", systemPrompt: "You are a test.", modelId: "gpt-6.2-sol",
                    nativeTools: [slowTool]))
                defer { session.close() }
                let timeout = Task {
                    try await Task.sleep(for: .seconds(10))
                    progress.finish()
                    session.close()
                }
                defer { timeout.cancel() }

                var handler = states.makeAsyncIterator()
                for try await event in session.send("What time is it?") {
                    if case .error(let message) = event { throw SelfTestError(message) }
                    guard case .toolStarted(_, "current_datetime") = event else { continue }
                    guard await handler.next() == .started else { throw SelfTestError("Native handler did not start") }
                    session.abort()
                    var text = ""
                    var ended = false
                    for try await replacement in session.send("Say hello") {
                        switch replacement {
                        case .error(let message): throw SelfTestError(message)
                        case .toolFinished: throw SelfTestError("Interrupted tool reached the replacement stream")
                        case .textDelta(let delta): text += delta
                        case .agentEnd: ended = true
                        default: break
                        }
                    }
                    guard ended, text.hasPrefix("Hello from the mock Codex backend!"), text.hasSuffix(".")
                    else { throw SelfTestError("Incomplete replacement reply: \(text)") }
                    guard await handler.next() == .cancelled else { throw SelfTestError("Native handler kept running after abort") }
                    return text
                }
                throw SelfTestError("The delayed tool did not start")
            }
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
                guard listed.text.contains("SKILLS: trip-prep") else { throw SelfTestError("not listed: \(listed.text.prefix(200))") }
                let r = try await turn("Use trip prep")
                guard r.tools.first?.hasPrefix("load_skill=# Skill: trip-prep") == true else { throw SelfTestError("load: \(r.tools)") }
                return "listed in prompt; load_skill → \(r.tools.first ?? "")"
            }
            await record("context.sectionsInPlace") {
                let toolbox = AssistantToolbox(assistant: assistant, context: context)
                try await runtime.start()
                let session = try await runtime.makeSession(PiSessionConfig(
                    id: "selftest-ctx-\(UUID().uuidString.prefix(6))", systemPrompt: assistant.systemPrompt + AssistantToolbox.guide,
                    modelId: "gpt-6.2-sol", reasoning: nil, history: [], mcpServers: [], nativeTools: toolbox.tools(),
                    sections: toolbox.sections))
                defer { session.close() }
                @MainActor func ask(_ prompt: String) async throws -> String {
                    var text = ""
                    for try await event in session.send(prompt) {
                        if case .textDelta(let d) = event { text += d }
                        if case .error(let m) = event { throw SelfTestError(m) }
                    }
                    return text
                }
                let before = try await ask("What do you know about me?")
                _ = try toolbox.remember(#"{"fact":"Allergic to peanuts"}"#)
                let changed = toolbox.sections
                try await session.updateSections(changed)
                let after = try await ask("What do you know about me?")
                func items(_ s: String) -> Int { Int(s.components(separatedBy: "ITEMS: ").last ?? "") ?? 0 }
                guard before.contains("TAP Air Portugal"), !before.contains("peanuts") else { throw SelfTestError("before: \(before)") }
                guard after.contains("peanuts"), after.contains("TAP Air Portugal") else { throw SelfTestError("after: \(after)") }
                guard items(after) > items(before) else { throw SelfTestError("history not retained: \(before) → \(after)") }
                return "same session: memory updated in place, history kept (\(items(before)) → \(items(after)) items)"
            }
            await record("skills.sh.find+install") {
                let found = try await turn("Look for skills about PDFs")
                guard found.tools.first?.contains("anthropics/skills/pdf") == true else { throw SelfTestError("find: \(found.tools)") }
                let installed = try await turn("Install the pdf skill")
                let skill = (try? context.fetch(FetchDescriptor<Skill>()))?.first { $0.sourceID == "anthropics/skills/pdf" }
                guard let skill, assistant.skillIDs.contains(skill.id), skill.instructions.count > 500 else { throw SelfTestError("install: \(installed.tools)") }
                return "installed \(skill.name) (\(skill.instructions.count) chars, \(skill.files.count) files: \(skill.files.keys.sorted().prefix(3)))"
            }
            await record("background.multiprocessor") {
                try await checkBackgroundMultiprocessing(mockBase: mock, app: app, context: context)
            }
            await record("schedule.endToEnd") {
                try await checkScheduledTasks(mockBase: mock, app: app, context: context)
            }
            await record("voice.backgroundClone") {
                try await checkBackgroundVoiceCloning(mockBase: mock, app: app, context: context)
            }
        }

        // Voice turn filtering: what counts as a real request.
        await record("conversation.utteranceFilter") {
            typealias H = UtteranceFilter.Heard
            let reply = "Lisbon looks lovely this weekend: sunny on Saturday with a high around 24 degrees."
            let cases: [(String, H, String?, UtteranceFilter.Verdict)] = [
                ("hallucinated thanks", H(text: "Thank you.", voicedSeconds: 0.5, avgLogprob: -0.6, noSpeechProb: 0.4), nil, .reject(.hallucination)),
                ("video outro", H(text: "Thanks for watching!", voicedSeconds: 1.8, avgLogprob: -0.9, noSpeechProb: 0.5), nil, .reject(.hallucination)),
                ("cough", H(text: "Okay.", voicedSeconds: 0.12, avgLogprob: -0.3, noSpeechProb: 0.1), nil, .reject(.tooShort)),
                ("mumble", H(text: "the fosh mendle", voicedSeconds: 1.1, avgLogprob: -1.6, noSpeechProb: 0.3), nil, .reject(.lowConfidence)),
                ("silence", H(text: "Hmm.", voicedSeconds: 0.9, avgLogprob: -1.1, noSpeechProb: 0.8), nil, .reject(.hallucination)),
                ("echo", H(text: "Lisbon looks lovely this weekend, sunny on Saturday", voicedSeconds: 2.4, avgLogprob: -0.3, noSpeechProb: 0.05), reply, .reject(.echo)),
                ("real question", H(text: "What's the weather like this weekend in Porto?", voicedSeconds: 1.9, avgLogprob: -0.25, noSpeechProb: 0.02), reply,
                 .accept("What's the weather like this weekend in Porto?")),
                ("short answer", H(text: "Yes.", voicedSeconds: 0.4, avgLogprob: -0.2, noSpeechProb: 0.05), reply, .accept("Yes.")),
                ("follow-up", H(text: "Tell me more about the second one.", voicedSeconds: 1.4, avgLogprob: -0.3, noSpeechProb: 0.03), reply,
                 .accept("Tell me more about the second one.")),
            ]
            var failures: [String] = []
            for (name, heard, last, expected) in cases {
                let got = UtteranceFilter.evaluate(heard, lastAssistantReply: last)
                if got != expected { failures.append("\(name): got \(got)") }
            }
            guard failures.isEmpty else { throw SelfTestError(failures.joined(separator: "; ")) }
            return "\(cases.count) cases ok (hallucinations, cough, mumble, echo rejected; questions, \"yes\", follow-ups accepted)"
        }
        // Talk modes and mute: when the mic may open on its own after a reply.
        await record("conversation.talkModes") {
            typealias C = ConversationController
            let cases: [(String, TalkMode, Bool, Bool, Bool, C.AfterReply)] = [
                ("tap, spoken turn", .tap, false, true, true, .followUpWindow),
                ("tap, typed turn", .tap, false, true, false, .stayIdle),
                ("tap, follow-ups off", .tap, false, false, true, .stayIdle),
                ("hands-free", .handsFree, false, false, false, .listen),
                ("hands-free muted", .handsFree, true, true, true, .stayIdle),
                ("tap muted", .tap, true, true, true, .stayIdle),
                ("push to talk", .pushToTalk, false, true, true, .stayIdle),
            ]
            var failures: [String] = []
            for (name, mode, muted, followUps, voice, expected) in cases {
                let got = C.afterReply(mode: mode, muted: muted, followUpWindow: followUps, spokenVoiceTurn: voice)
                if got != expected { failures.append("\(name): \(got)") }
            }
            if C.mayListenUnprompted(mode: .tap, muted: true) { failures.append("muted mic may barge in") }
            if C.mayListenUnprompted(mode: .pushToTalk, muted: false) { failures.append("push to talk may barge in") }
            if !C.mayListenUnprompted(mode: .handsFree, muted: false) { failures.append("hands-free can't barge in") }
            guard failures.isEmpty else { throw SelfTestError(failures.joined(separator: "; ")) }
            return "\(cases.count) cases ok (muted and push to talk never reopen the mic or barge in)"
        }
        // Rich replies: markdown blocks, images pulled out of text, tables and code.
        await record("rich.markdownBlocks") {
            let reply = """
            ## Lisbon picks
            Here are **three** places:
            - Cervejaria Ramiro
            - Sea Me
              1. Grilled fish
            ![Garlic prawns](https://upload.wikimedia.org/prawns.jpg)

            | Place | Price |
            |---|---|
            | Ramiro | €€ |
            > Book ahead on weekends.
            ```html
            <p>hi</p>
            ```
            ---
            """
            let blocks = Markdown.blocks(reply)
            let kinds = blocks.map { block -> String in
                switch block {
                case .heading: "h"
                case .paragraph: "p"
                case .listItem(_, let level, _): "li\(level)"
                case .quote: "q"
                case .code(let lang, _): "code:\(lang)"
                case .table(let header, let rows): "table\(header.count)x\(rows.count)"
                case .image(_, let url): url.hasPrefix("https://") ? "img" : "img?"
                case .rule: "hr"
                }
            }
            let expected = ["h", "p", "li0", "li0", "li1", "img", "table2x1", "q", "code:html", "hr"]
            guard kinds == expected else { throw SelfTestError("got \(kinds)") }
            return kinds.joined(separator: " ")
        }
        await record("speech.skipsMarkdown") {
            let reply = "Here's the comparison.\n| Place | Price |\n|---|---|\n| Ramiro | 30 |\n![Prawns](https://x.org/p.jpg)\n```swift\nlet secret = 1\n```\nRamiro is the classic choice. ![inline](https://x.org/i.jpg) Enjoy!"
            var chunker = SentenceChunker()
            var spoken: [String] = []
            // Feed it in small pieces, like a stream.
            var index = reply.startIndex
            while index < reply.endIndex {
                let next = reply.index(index, offsetBy: 7, limitedBy: reply.endIndex) ?? reply.endIndex
                spoken += chunker.append(String(reply[index..<next]))
                index = next
            }
            spoken += chunker.flush()
            let said = spoken.joined(separator: " ")
            for bad in ["Place", "Ramiro | 30", "secret", "x.org", "Prawns", "inline", "|"] where said.contains(bad) {
                throw SelfTestError("spoke \"\(bad)\": \(said)")
            }
            guard said.contains("comparison"), said.contains("classic choice"), said.contains("Enjoy") else { throw SelfTestError(said) }
            return "spoken: \(said)"
        }
        await record("tools.htmlFile") {
            guard let tool = NativeTools.builtIn().first(where: { $0.name == "create_html_file" }) else { throw SelfTestError("missing tool") }
            let args = #"{"title":"Weekend plan","html":"<h1>Saturday</h1><p>Alfama walk</p>"}"#
            let output = try await tool.handler(args)
            guard let id = GeneratedFiles.ids(inToolOutput: output).first, let file = GeneratedFiles.file(id: id) else {
                throw SelfTestError(output)
            }
            let html = try String(contentsOf: file.url, encoding: .utf8)
            guard html.contains("viewport"), html.contains("<title>Weekend plan</title>"), html.contains("Alfama") else {
                throw SelfTestError(html)
            }
            return "\(file.filename) (\(html.count) chars)"
        }
        await record("tools.imageSearch") {
            let results = try await NativeTools.searchImages(query: "red panda", limit: 3, session: .shared)
            guard let first = results.first, let url = URL(string: first.imageURL) else { throw SelfTestError("no results") }
            let image = try await RemoteImageCache.shared.load(url)
            return "\(results.count) results; loaded \(Int(image.size.width))×\(Int(image.size.height)) \(first.title)"
        }
        await record("share.inbox") {
            guard ShareInbox.isAvailable else { throw SelfTestError("App Group container unavailable (\(ShareInbox.groupID ?? "no group id"))") }
            _ = ShareInbox.takeAll()
            let article = SharedArticle(url: "https://example.com/story", title: "A story", text: "Body text.", note: "")
            guard ShareInbox.post(article) else { throw SelfTestError("post failed") }
            let taken = ShareInbox.takeAll()
            guard taken.map(\.id) == [article.id], ShareInbox.takeAll().isEmpty else { throw SelfTestError("took \(taken.count)") }
            let message = ChatMessage(role: "user", text: article.request)
            message.attachmentURL = article.url
            message.attachmentTitle = article.title
            message.attachmentText = String(repeating: "word ", count: 3_000)
            let prompt = message.agentText(articleLimit: 1_000)
            guard prompt.hasPrefix("Summarize this for me."), prompt.contains("url=\"https://example.com/story\""),
                  prompt.contains("truncated") else { throw SelfTestError(String(prompt.prefix(300))) }
            return "round trip ok; prompt \(prompt.count) chars with article block"
        }
        // Canvas apps: create, find by id, edit, revert, pin — what the agent's app tools do.
        await record("apps.toolbox") {
            let toolbox = AppsToolbox(context: context, assistantID: nil)
            let created = try toolbox.createApp(#"{"name":"Selftest Counter","html":"<button id=b>Count: 0</button>","description":"Counts taps","symbol":"plus.circle"}"#)
            guard let id = AppsToolbox.ids(inToolOutput: created).first else { throw SelfTestError(created) }
            guard toolbox.section.contains("[\(id)] Selftest Counter, v1") else { throw SelfTestError("not in <apps>: \(toolbox.section)") }
            let read = try toolbox.readApp(#"{"id":"\#(id)"}"#)
            guard read.contains("<button id=b>Count: 0</button>") else { throw SelfTestError(read) }
            _ = try toolbox.updateApp(#"{"id":"\#(id)","edits":[{"find":"Count: 0","replace":"Taps: 0"}],"note":"relabel","pin":true}"#)
            let app = try toolbox.app(id)
            guard app.version == 2, app.html.contains("Taps: 0"), app.pinned else { throw SelfTestError("v\(app.version) \(app.html)") }
            do {
                _ = try toolbox.updateApp(#"{"id":"\#(id)","edits":[{"find":"nothing like this","replace":"x"}]}"#)
                throw SelfTestError("a missing find text was accepted")
            } catch let error as ToolError where error.message.contains("appears 0 times") {}
            _ = try toolbox.revertApp(#"{"id":"\#(id)","version":1}"#)
            guard app.version == 3, app.html.contains("Count: 0"), app.history.count == 2 else { throw SelfTestError("revert: v\(app.version)") }
            guard (try? toolbox.app("selftest counter"))?.shortID == id else { throw SelfTestError("lookup by name failed") }
            // Apps belong to their assistant: another assistant's tools can't see this one.
            let owner = UUID()
            let mine = AppsToolbox(context: context, assistantID: owner)
            let other = AppsToolbox(context: context, assistantID: UUID())
            var extras: [CanvasApp] = []
            for n in 1...5 {
                let out = try mine.createApp(#"{"name":"Rail \#(n)","html":"<p>\#(n)</p>","pin":true}"#)
                extras.append(try mine.app(AppsToolbox.ids(inToolOutput: out).first ?? ""))
                if n == 5, !out.contains("Not pinned") { throw SelfTestError("5th pin accepted: \(out)") }
            }
            let pinnedCount = CanvasApp.pinned(owner: owner, in: context).count
            guard pinnedCount == CanvasApp.maxPinned, !extras[4].pinned else { throw SelfTestError("\(pinnedCount) pinned") }
            guard (try? other.app(extras[0].shortID)) == nil, !other.section.contains("Rail 1"),
                  mine.section.contains("Rail 1") else { throw SelfTestError("not scoped: \(other.section)") }
            extras[4].pin(in: context, replacing: extras[0])
            guard extras[4].pinned, !extras[0].pinned, CanvasApp.pinned(owner: owner, in: context).count == CanvasApp.maxPinned
            else { throw SelfTestError("replace failed") }
            let panel = AppPanelModel()
            panel.attach(to: owner, context: context)
            let live = AppsToolbox(context: context, assistantID: owner) { panel.document }
            let outsider = AppsToolbox(context: context, assistantID: UUID()) { panel.document }
            panel.open(extras[0])
            guard Set(live.tools().map(\.name)).isSuperset(of: ["list_app_tools", "call_app_tool"]) else {
                throw SelfTestError("WebMCP tools were not registered with Pi")
            }
            do {
                _ = try await outsider.listAppTools("{}")
                throw SelfTestError("Another assistant could discover the live app")
            } catch let error as ToolError where error.message.contains("no active canvas") {}
            do {
                _ = try await live.callAppTool(#"{"id":"\#(extras[1].shortID)","name":"jarvis_inspect","arguments":{}}"#)
                throw SelfTestError("A call for another app reached the current canvas")
            } catch let error as ToolError where error.message.contains("not open") {}
            do {
                _ = try await live.callAppTool(#"{"id":"\#(extras[0].shortID)","name":"jarvis_inspect","arguments":[]}"#)
                throw SelfTestError("Non-object WebMCP arguments reached the canvas")
            } catch let error as ToolError where error.message.contains("JSON object") {}
            for (index, candidate) in extras.prefix(2).enumerated() {
                panel.open(candidate)
                panel.isFullScreen = true
                guard panel.document != nil else { throw SelfTestError("canvas did not open") }
                if index == 0 { candidate.ownerID = UUID() } else { context.delete(candidate) }
                try context.save()
                guard panel.openApp == nil else { throw SelfTestError("unavailable canvas is still accessible") }
                let remaining = try context.fetch(FetchDescriptor<CanvasApp>(
                    predicate: #Predicate { $0.creatorAssistantID == owner }
                ))
                panel.closeIfMissing(from: remaining.map(\.id))
                guard !panel.isFullScreen else { throw SelfTestError("unavailable canvas stayed fullscreen") }
            }
            for extra in extras where extra.modelContext != nil { context.delete(extra) }
            context.delete(app)
            try context.save()
            return "id \(id): created, listed in <apps>, edited (v2), bad edit rejected, reverted (v3), pinned; scoped per assistant; rail capped at \(CanvasApp.maxPinned), replace works"
        }
        await record("conversation.stopCommands") {
            let stops = ["Stop.", "Jarvis, stop!", "Never mind", "hold on please", "OK stop", "Wait."]
            let requests = ["Stop the timer in ten minutes", "What's at the bus stop?", "Wait, what about tomorrow?", "Cancel my 3pm meeting"]
            let missed = stops.filter { !ConversationController.isStopCommand($0, assistantName: "Jarvis") }
            let wrong = requests.filter { ConversationController.isStopCommand($0, assistantName: "Jarvis") }
            guard missed.isEmpty, wrong.isEmpty else { throw SelfTestError("missed \(missed), wrongly stopped \(wrong)") }
            return "\(stops.count) stop phrases cut the reply; \(requests.count) real requests are queued"
        }
        // web_fetch page cleanup (crashed on any HTML page in the Nov 20 build: bad regex + try!).
        await record("tools.htmlReadable") {
            let html = """
            <html><head><title>Caf&eacute; &amp; Bar</title><style>p{}</style></head><body><nav>Menu</nav>
            <main><h1>Opening\u{00a0}\u{00a0}hours</h1><p>Mon&nbsp;&ndash;&nbsp;Fri:\t 8 to 6</p><ul><li>Espresso</li><li>Pastel de nata</li></ul>
            <!-- ad --><script>track()</script>\(String(repeating: "<p>More text here.</p>", count: 40))</main></body></html>
            """
            let page = HTMLText.readable(fromDocument: html)
            guard page.text.contains("Opening hours"), page.text.contains("• Espresso"), !page.text.contains("track()"),
                  !page.text.contains("Menu") else { throw SelfTestError(String(page.text.prefix(300))) }
            return "title \"\(page.title)\", \(page.text.count) chars, nbsp/tabs collapsed, chrome stripped"
        }
        await record("context.toolResultsAfterRebuild") {
            let q = ChatMessage(role: "user", text: "Find seafood places in Lisbon")
            let a = ChatMessage(role: "assistant", text: "Cervejaria Ramiro and Sea Me are great.")
            a.toolContext = "• web_search: 1. Cervejaria Ramiro — garlic prawns\n2. Sea Me — grilled fish\n3. Marisqueira Azul"
            let block = ConversationController.earlierToolResults([q, a])
            guard block.contains("Marisqueira Azul"), block.contains("Find seafood places") else { throw SelfTestError(block) }
            return "rebuilt sessions get earlier tool results (\(block.count) chars)"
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

    /// Drive the same WKWebView and tool bridge used by an open canvas. A fresh coordinator
    /// for each visit ensures a successful reread comes from app storage, not JavaScript memory.
    private static func checkCanvasWebTools() async throws -> String {
        let html = """
        <!doctype html><meta charset="utf-8"><output id="saved"></output><output id="card"></output>
        <input aria-label="Note text"><button>Save note</button>
        <script>
        document.querySelector("button").onclick = () => {
          const value = document.querySelector("input").value;
          localStorage.setItem("note", value);
          document.getElementById("saved").textContent = value;
        };
        const card = document.getElementById("card");
        card.textContent = window.jarvisState.read("card")?.title ?? "";
        window.addEventListener("jarvisstatechange", event => {
          if (event.detail.key === "card") card.textContent = event.detail.value.title;
        });
        document.modelContext.registerTool({
          name: "read_note",
          description: "Read the saved note",
          inputSchema: { type: "object", properties: {} },
          execute: async () => ({content: [{type: "text", text: localStorage.getItem("note") ?? "EMPTY_NOTE"}]})
        });
        document.modelContext.registerTool({
          name: "write_note",
          description: "Save the supplied text",
          inputSchema: { type: "object", properties: {note: {type: "string"}}, required: ["note"] },
          execute: async ({note}) => {
            localStorage.setItem("note", note);
            const output = document.getElementById("saved");
            output.textContent = note;
            return {content: [{type: "text", text: output.textContent}]};
          }
        });
        document.modelContext.registerTool({
          name: "check_emit_player_turn",
          description: "Emit a player turn handoff for self-test",
          inputSchema: { type: "object", properties: {} },
          execute: async () => {
            window.jarvisTurn.handOff("Placed X in center");
            return { ok: true };
          }
        });
        </script>
        """
        guard let window = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.keyWindow != nil })?.keyWindow else { throw SelfTestError("No canvas host window") }

        let testContainer = try ModelContainer(for: CanvasApp.self, CanvasAppVersion.self,
                                               configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let owner = UUID()
        func visit(_ appID: String, _ check: (CanvasDocument, CanvasWebView.Coordinator, PiNativeTool) async throws -> Void) async throws {
            let host = UIView(frame: CGRect(x: 0, y: 0, width: 2, height: 2))
            host.isUserInteractionEnabled = false
            host.accessibilityElementsHidden = true
            window.addSubview(host)
            let app = CanvasApp(name: "Test canvas", html: html, creatorAssistantID: owner)
            app.shortID = appID
            testContainer.mainContext.insert(app)
            let document = CanvasDocument(app: app)
            let session = document.webSession
            let native = AppsToolbox(context: testContainer.mainContext, assistantID: owner) { document }.tools()
            guard let list = native.first(where: { $0.name == "list_app_tools" }),
                  let call = native.first(where: { $0.name == "call_app_tool" }) else {
                throw SelfTestError("WebMCP handlers missing")
            }
            session.attach(host, fullScreen: false)
            defer { session.detach(host); host.removeFromSuperview() }
            var pageError = ""
            session.onError = { pageError = $0 }
            session.onActivity = { [weak document] activity in document?.recordUserActivity(activity) }
            session.onTurnModeHint = { [weak document] enabled in document?.applyTurnModeHint(enabled) }
            session.load(html, appID: appID, token: 0)
            let deadline = ContinuousClock.now.advanced(by: .seconds(15))
            while true {
                if let tools = try? await list.handler("{}"), tools.contains(appID), tools.contains("read_note"), tools.contains("write_note"),
                   tools.contains("jarvis_user_activity"), tools.contains("Save the supplied text"), tools.contains("note") { break }
                if !pageError.isEmpty { throw SelfTestError("Canvas registration: \(pageError)") }
                guard ContinuousClock.now < deadline else { throw SelfTestError("Timed out waiting for registered canvas tools") }
                try await Task.sleep(for: .milliseconds(100))
            }
            try await check(document, session, call)
        }

        // The test IDs are outside the six-character namespace used by real user apps.
        let marker = "canvas-note-" + UUID().uuidString
        let stateMarker = "visible-card-" + UUID().uuidString
        func checkSavedCard(_ session: CanvasWebView.Coordinator) async throws {
            let result = try await session.callWebTool(name: "jarvis_read_state", arguments: ["key": "card"])
            let card = try JSONDecoder().decode([String: String].self, from: Data(result.utf8))
            guard card["title"] == stateMarker else { throw SelfTestError("Incorrect saved card: \(result)") }
            let screen = try await session.callWebTool(name: "jarvis_inspect", arguments: [:])
            guard screen.contains(stateMarker) else { throw SelfTestError("Card missing from rendered page: \(screen)") }
        }
        try await visit("jarvis-test-a") { document, session, call in
            let args = #"{"id":"jarvis-test-a","name":"write_note","arguments":{"note":"\#(marker)"}}"#
            let result = try await call.handler(args)
            guard result.contains(marker) else { throw SelfTestError("Tool did not update the live document: \(result)") }
            // After a mutating agent tool with no user tap, context must report no user move yet.
            guard let idleNote = document.liveActivityContextNote(), idleNote.contains("No user tap or input") else {
                throw SelfTestError("Expected no-user-move context after agent tool: \(document.liveActivityContextNote() ?? "nil")")
            }
            // Trigger explicit turn handoff from the canvas page and verify Swift & JS activity both reflect it.
            _ = try await session.callWebTool(name: "check_emit_player_turn", arguments: [:])
            let waitTurn = ContinuousClock.now.advanced(by: .seconds(3))
            while !document.hasPendingUserMove && ContinuousClock.now < waitTurn {
                try await Task.sleep(for: .milliseconds(50))
            }
            guard document.hasPendingUserMove, document.latestUserActivity?.summary.contains("Placed X in center") == true else {
                throw SelfTestError("Canvas turn handoff did not reach CanvasDocument: \(String(describing: document.latestUserActivity))")
            }
            let actBeforeAgent = try await session.callWebTool(name: "jarvis_user_activity", arguments: [:])
            guard actBeforeAgent.contains("\"userActedSinceLastAgentTool\":true"), actBeforeAgent.contains("Placed X in center") else {
                throw SelfTestError("jarvis_user_activity missed user move: \(actBeforeAgent)")
            }
            guard let moveNote = document.liveActivityContextNote(), moveNote.contains("Placed X in center") else {
                throw SelfTestError("Live activity context missed user move: \(document.liveActivityContextNote() ?? "nil")")
            }
            // Also check FloatingCorner snapping math across all 4 corners on an iPad-sized canvas.
            let ipad = CGSize(width: 820, height: 1180)
            let dock = CGSize(width: 58, height: 224)
            guard FloatingCorner.nearest(to: CGPoint(x: 40, y: 80), in: ipad) == .topLeading,
                  FloatingCorner.nearest(to: CGPoint(x: 780, y: 80), in: ipad) == .topTrailing,
                  FloatingCorner.nearest(to: CGPoint(x: 40, y: 1100), in: ipad) == .bottomLeading,
                  FloatingCorner.nearest(to: CGPoint(x: 780, y: 1100), in: ipad) == .bottomTrailing else {
                throw SelfTestError("FloatingCorner.nearest returned unexpected corner")
            }
            let cClear = FloatingCorner.bottomTrailing.center(in: ipad, dockSize: dock, bottomClearance: 74)
            let cBase = FloatingCorner.bottomTrailing.center(in: ipad, dockSize: dock, bottomClearance: 0)
            guard cClear.y < cBase.y else { throw SelfTestError("Bottom clearance did not lift floating dock") }

            struct Inspection: Decodable {
                struct Control: Decodable { let id: String; let label: String }
                let controls: [Control]
            }
            let page = try await session.callWebTool(name: "jarvis_inspect", arguments: [:])
            let controls = try JSONDecoder().decode(Inspection.self, from: Data(page.utf8)).controls
            guard let field = controls.first(where: { $0.label == "Note text" }),
                  let save = controls.first(where: { $0.label == "Save note" }) else {
                throw SelfTestError("Canvas inspection missed the note editor: \(page)")
            }
            _ = try await session.callWebTool(name: "jarvis_fill", arguments: ["id": field.id, "value": "legacy-" + marker])
            _ = try await session.callWebTool(name: "jarvis_activate", arguments: ["id": save.id])
            let saved = try await session.callWebTool(name: "read_note", arguments: [:])
            guard saved.contains("legacy-" + marker) else { throw SelfTestError("Form save failed: \(saved)") }
            let actJSON = try await session.callWebTool(name: "jarvis_user_activity", arguments: [:])
            guard actJSON.contains("\"userActedSinceLastAgentTool\":false") else {
                throw SelfTestError("Expected mutating agent tool to reset userActedSinceLastAgentTool: \(actJSON)")
            }
            _ = try await session.callWebTool(name: "jarvis_save_state", arguments: [
                "key": "card", "value": ["title": stateMarker]
            ])
            try await checkSavedCard(session)
            do {
                _ = try await session.callWebTool(name: "missing_tool", arguments: [:])
            } catch {
                return
            }
            throw SelfTestError("Calling a missing canvas tool succeeded")
        }
        try await visit("jarvis-test-a") { _, session, call in
            let result = try await call.handler(#"{"id":"jarvis-test-a","name":"read_note","arguments":{}}"#)
            guard result.contains("legacy-" + marker) else { throw SelfTestError("Saved note lost on reopen: \(result)") }
            try await checkSavedCard(session)
        }
        try await visit("jarvis-test-b") { _, session, _ in
            let card = try await session.callWebTool(name: "jarvis_read_state", arguments: ["key": "card"])
            guard card == "null" else { throw SelfTestError("Other app has saved card: \(card)") }
            let result = try await session.callWebTool(name: "read_note", arguments: [:])
            guard result.contains("EMPTY_NOTE"), !result.contains(marker) else {
                throw SelfTestError("Independent canvas read the wrong storage: \(result)")
            }
        }
        return "Pi discovered and ran registered tools, turn handoff & activity tracking verified, floating corner snap ok, native form filled and saved, state-change rendered, missing tool rejected, storage restored and isolated"
    }

    /// Drive actual view appearance transitions while the production player renders local speech.
    private static func checkNavigationPlayback(app: AppModel, context: ModelContext) async throws -> String {
        let assistants = try context.fetch(FetchDescriptor<Assistant>(sortBy: [SortDescriptor(\.sortOrder)]))
        guard assistants.count >= 2,
              let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first(where: { $0.keyWindow != nil })
        else { throw SelfTestError("Requires two assistants and a foreground window") }

        let first = app.selectAssistant(assistants[0], context: context)
        let chatID = first.conversation.id
        let samples = await SystemSpeech.synthesize("Please keep reading while I return to my list of assistants.", language: "en")
        guard samples.count >= 24_000 else { throw SelfTestError("Local speech synthesis failed") }

        let previousWindow = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        let sidebar = SidebarView(selection: .constant(nil)).environment(app).modelContainer(context.container)
        let navigation = UINavigationController(rootViewController: UIHostingController(rootView: sidebar))
        window.rootViewController = navigation
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            previousWindow?.makeKey()
            app.audio.stopPlayback()
            app.selectAssistant(assistants[0], context: context)
        }

        func showChat(_ controller: ConversationController) {
            let view = ConversationView(controller: controller).environment(app).modelContainer(context.container)
            navigation.pushViewController(UIHostingController(rootView: view), animated: false)
        }
        showChat(first)
        try await Task.sleep(for: .milliseconds(150))
        app.audio.enqueue(samples + samples + samples)
        let generation = app.audio.playbackGeneration
        var rendered = false
        for _ in 0..<40 {
            try await Task.sleep(for: .milliseconds(50))
            if app.audio.isPlaying && app.audio.outputLevel > 0.01 { rendered = true; break }
        }
        guard rendered else { throw SelfTestError("Playback meter detected no speech") }

        navigation.popViewController(animated: false)
        try await Task.sleep(for: .milliseconds(350))
        guard navigation.viewControllers.count == 1, app.activeConversation === first, app.audio.isPlaying,
              app.audio.playbackGeneration == generation else { throw SelfTestError("Playback stopped upon returning to sidebar") }
        let reopened = app.selectAssistant(assistants[0], context: context)
        showChat(reopened)
        try await Task.sleep(for: .milliseconds(200))
        guard reopened === first, reopened.conversation.id == chatID, app.audio.isPlaying,
              app.audio.playbackGeneration == generation else { throw SelfTestError("Reopening the conversation interrupted playback") }

        navigation.popViewController(animated: false)
        let second = app.selectAssistant(assistants[1], context: context)
        showChat(second)
        try await Task.sleep(for: .milliseconds(150))
        guard second !== first, app.activeConversation === second, !app.audio.isPlaying,
              app.audio.playbackGeneration != generation else { throw SelfTestError("Playback survived switching assistants") }
        return "Local speech rendered; sidebar and return preserved playback and controller; assistant switch stopped playback"
    }

    /// End-to-end multi-processor check: background app build running in parallel with foreground news,
    /// automatic chronological delivery + live section sync, worker pool queueing + cancellation,
    /// detaching an in-flight foreground turn to background, and cross-conversation persistence.
    private static func checkBackgroundMultiprocessing(mockBase: String, app: AppModel, context: ModelContext) async throws -> String {
        let runtime = PiRuntime(credentials: { fakeJWT }, options: .init(baseURLOverride: URL(string: mockBase + "/backend-api")))
        runtime.reattachIfNeeded()
        try await runtime.start()

        let previousSpeak = app.speakResponses
        let previousBG = app.backgroundProcessing
        let previousMax = app.tasks.maxConcurrentWorkers
        let previousAssistant = app.activeConversation?.assistant
        app.speakResponses = false
        app.backgroundProcessing = true
        app.tasks.runtimeOverride = runtime

        let assistant = Assistant(name: "MultiProcTest", systemPrompt: "You are a test assistant.")
        assistant.nativeToolsEnabled = true
        context.insert(assistant)
        try context.save()

        let controller = app.selectAssistant(assistant, context: context)
        controller.runtimeOverride = runtime

        defer {
            app.tasks.cancelAll(for: assistant.id)
            app.tasks.clearFinished(for: assistant.id)
            app.tasks.runtimeOverride = nil
            app.tasks.maxConcurrentWorkers = previousMax
            app.speakResponses = previousSpeak
            app.backgroundProcessing = previousBG
            controller.runtimeOverride = nil
            app.endConversation()
            for canvas in (try? context.fetch(FetchDescriptor<CanvasApp>())) ?? [] where canvas.ownerID == assistant.id {
                context.delete(canvas)
            }
            context.delete(assistant)
            try? context.save()
            if let previousAssistant, previousAssistant.modelContext != nil, !previousAssistant.isDeleted {
                _ = app.selectAssistant(previousAssistant, context: context)
            }
            runtime.shutdown()
        }

        func waitUntil(timeout: Duration = .seconds(15), _ description: String, condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now.advanced(by: timeout)
            while !condition() {
                if ContinuousClock.now >= deadline { throw SelfTestError("Timed out waiting for: \(description)") }
                try await Task.sleep(for: .milliseconds(40))
            }
        }

        // 1. Ask to build an app → delegates immediately to background worker; ask for news WHILE it runs!
        controller.send("Build me a pomodoro app")
        try await waitUntil("foreground ack after starting background app") {
            controller.phase == .idle && controller.messages.count >= 2
        }
        guard let bgTask = app.tasks.tasks(for: assistant.id).first(where: { $0.title == "Pomodoro timer app" }) else {
            throw SelfTestError("Background task was not created; messages=\(controller.messages.map(\.text))")
        }
        guard bgTask.status == .running else {
            throw SelfTestError("Expected background task to still be running when foreground finished; status=\(bgTask.status)")
        }

        // Immediately ask for today's news while the app worker is still building in the background.
        controller.send("What is the news for this day?")
        try await waitUntil("foreground news reply") {
            controller.phase == .idle && controller.messages.count >= 4
        }
        let newsReply = controller.messages[3].text
        guard newsReply.contains("exoplanet") else {
            throw SelfTestError("Unexpected news reply: \(newsReply)")
        }
        guard bgTask.status == .running else {
            throw SelfTestError("News did not finish concurrently before background app completed (status=\(bgTask.status))")
        }

        // Wait for the background app build to finish and deliver back into the conversation.
        try await waitUntil("background app completion and delivery") {
            bgTask.status == .completed && bgTask.isDelivered && controller.messages.count >= 5
        }
        guard let appID = bgTask.appIDs.first else { throw SelfTestError("Background worker did not record created appID") }
        guard controller.deliveredAppEvent?.shortID == appID else {
            throw SelfTestError("deliveredAppEvent mismatch: \(String(describing: controller.deliveredAppEvent)) vs \(appID)")
        }
        let deliveredMessage = controller.messages[4]
        guard deliveredMessage.backgroundTaskTitle == "Pomodoro timer app",
              deliveredMessage.appIDs.contains(appID),
              deliveredMessage.text.contains("Pomodoro timer app is ready") else {
            throw SelfTestError("Delivered message mismatch: title=\(deliveredMessage.backgroundTaskTitle) apps=\(deliveredMessage.appIDs) text=\(deliveredMessage.text)")
        }
        let savedCanvas = (try? context.fetch(FetchDescriptor<CanvasApp>()))?.first { $0.shortID == appID }
        guard savedCanvas?.name == "Pomodoro Timer" else {
            throw SelfTestError("CanvasApp not persisted in SwiftData for \(appID)")
        }

        // Verify live in-place section sync (<background_tasks> and <apps>) on the foreground session.
        controller.send("Status of background")
        try await waitUntil("foreground section sync reply") {
            controller.phase == .idle && controller.messages.count >= 7
        }
        let syncReply = controller.messages[6].text
        guard syncReply.contains("task=true"), syncReply.contains("app=true") else {
            throw SelfTestError("Live sections did not reflect completed task/app: \(syncReply)")
        }

        // 2. Concurrency cap queueing + cancellation + queue pumping.
        app.tasks.maxConcurrentWorkers = 2
        let j1 = app.tasks.enqueue(title: "Slow Job 1", prompt: "WORKER_SLOW_JOB 1", kind: .general,
                                   assistant: assistant, conversationID: controller.conversation.id,
                                   originatedByVoice: false, app: app, context: context)
        let j2 = app.tasks.enqueue(title: "Slow Job 2", prompt: "WORKER_SLOW_JOB 2", kind: .general,
                                   assistant: assistant, conversationID: controller.conversation.id,
                                   originatedByVoice: false, app: app, context: context)
        let j3 = app.tasks.enqueue(title: "Slow Job 3", prompt: "WORKER_SLOW_JOB 3", kind: .general,
                                   assistant: assistant, conversationID: controller.conversation.id,
                                   originatedByVoice: false, app: app, context: context)
        guard j1.status == .running, j2.status == .running, j3.status == .queued else {
            throw SelfTestError("Queueing failed: j1=\(j1.status) j2=\(j2.status) j3=\(j3.status)")
        }
        app.tasks.cancel(j1.id)
        guard j1.status == .cancelled, j3.status == .running else {
            throw SelfTestError("Cancel/pump failed: j1=\(j1.status) j3=\(j3.status)")
        }
        try await waitUntil("queued jobs finish") {
            j2.status == .completed && j3.status == .completed && j2.isDelivered && j3.isDelivered
        }
        app.tasks.maxConcurrentWorkers = 4

        // 3. Detaching an in-flight foreground turn into background, then asking news immediately.
        let countBeforeDetach = controller.messages.count
        controller.send("Detach slow task")
        try await waitUntil("slow foreground turn streaming") {
            controller.canMoveToBackground && controller.phase == .responding
        }
        controller.moveCurrentTurnToBackground()
        guard controller.phase == .idle else { throw SelfTestError("Foreground did not become idle after detach") }
        guard let detached = app.tasks.activeTasks(for: assistant.id).first(where: { $0.wasDetachedFromForeground }) else {
            throw SelfTestError("Detached task missing from activeTasks")
        }
        controller.send("What is the news for this day?")
        try await waitUntil("foreground news after detach") {
            controller.phase == .idle && controller.messages.count >= countBeforeDetach + 3
        }
        guard detached.status == .running else {
            throw SelfTestError("News after detach did not finish while detached task was still running")
        }
        try await waitUntil("detached task completion delivery") {
            detached.status == .completed && detached.isDelivered
                && controller.messages.contains(where: { $0.text.contains("Detached task completed cleanly") })
        }

        // 4. Cross-conversation persistence: start job on convA, switch to convB before completion.
        let convA = controller.conversation
        let convAMessagesBefore = convA.messages.count
        let crossJob = app.tasks.enqueue(title: "Cross-chat job", prompt: "WORKER_SLOW_JOB cross", kind: .research,
                                         assistant: assistant, conversationID: convA.id,
                                         originatedByVoice: false, app: app, context: context)
        controller.newConversation()
        let convB = controller.conversation
        guard convB.id != convA.id else { throw SelfTestError("Failed to open new conversation") }
        try await waitUntil("cross-conversation job completion") {
            crossJob.status == .completed && crossJob.isDelivered
        }
        guard convA.messages.count == convAMessagesBefore + 1, convB.messages.isEmpty, crossJob.isUnread else {
            throw SelfTestError("Cross-conversation persistence mismatch: convA=\(convA.messages.count) convB=\(convB.messages.count) unread=\(crossJob.isUnread)")
        }

        return "Concurrent app build + foreground news ok; chronological delivery + section sync ok; pool cap/cancel/pump ok; foreground detach ok; cross-conversation persistence ok"
    }

    /// End-to-end scheduled tasks check: date math, notification deep-link round-trip, agent-created
    /// daily schedule, live worker execution into the originating chat, deep-link tap routing +
    /// one-shot auto-disable, and toolbox update/delete.
    private static func checkScheduledTasks(mockBase: String, app: AppModel, context: ModelContext) async throws -> String {
        // 1. Pure schedule math & NotificationRoute round-trip.
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        let ref = cal.date(from: DateComponents(year: 2026, month: 11, day: 25, hour: 10, minute: 0))! // Wednesday 10:00 UTC
        let dummyAssistantID = UUID()

        let dailyPast = ScheduledTask(title: "Morning", prompt: "p", kind: .daily, hour: 8, minute: 30, assistantID: dummyAssistantID)
        let dailyNext = dailyPast.computeNextRun(after: ref, calendar: cal)
        guard let dailyNext, cal.component(.day, from: dailyNext) == 26,
              cal.component(.hour, from: dailyNext) == 8, cal.component(.minute, from: dailyNext) == 30 else {
            throw SelfTestError("Daily rollover wrong: \(String(describing: dailyNext))")
        }

        let parsedDays = ScheduledTask.parseWeekdays(["mon", "fri"])
        guard parsedDays == [2, 6] else { throw SelfTestError("parseWeekdays: \(parsedDays)") }
        let parsedTime = ScheduledTask.parseTime("6:45 PM")
        guard parsedTime?.hour == 18, parsedTime?.minute == 45 else { throw SelfTestError("parseTime: \(String(describing: parsedTime))") }
        let weekly = ScheduledTask(title: "Weekly", prompt: "p", kind: .weekly, hour: 9, minute: 0, weekdays: parsedDays, assistantID: dummyAssistantID)
        let weeklyNext = weekly.computeNextRun(after: ref, calendar: cal)
        guard let weeklyNext, cal.component(.weekday, from: weeklyNext) == 6, cal.component(.day, from: weeklyNext) == 27 else {
            throw SelfTestError("Weekly next wrong: \(String(describing: weeklyNext))")
        }

        let interval = ScheduledTask(title: "Fast", prompt: "p", kind: .interval, intervalMinutes: 5, assistantID: dummyAssistantID)
        guard interval.intervalMinutes == 15 else { throw SelfTestError("Interval min clamp failed: \(interval.intervalMinutes)") }

        let preview = NotificationService.notificationPreview(from: "## **Tech** news\n```js\ncode()\n```\nCheck [link](https://x.com) now.")
        guard preview == "Tech news Check link now." else { throw SelfTestError("Preview sanitize: \(preview)") }

        let route = NotificationRoute(assistantID: dummyAssistantID, conversationID: UUID(), scheduleID: UUID(), messageID: UUID(), appShortID: "abc123", action: .runDue)
        guard NotificationRoute(userInfo: route.userInfo) == route else { throw SelfTestError("userInfo round-trip failed") }
        guard let url = route.deepLinkURL, NotificationRoute(url: url) == route else {
            throw SelfTestError("URL round-trip failed: \(String(describing: route.deepLinkURL))")
        }

        // 2. Real agent scheduling + execution + notification deep-link routing against mock backend.
        let runtime = PiRuntime(credentials: { fakeJWT }, options: .init(baseURLOverride: URL(string: mockBase + "/backend-api")))
        runtime.reattachIfNeeded()
        try await runtime.start()

        let previousSpeak = app.speakResponses
        let previousBG = app.backgroundProcessing
        let previousAssistant = app.activeConversation?.assistant
        app.speakResponses = false
        app.backgroundProcessing = true
        app.tasks.runtimeOverride = runtime

        let assistant = Assistant(name: "ScheduleTest", systemPrompt: "You are a test assistant.")
        assistant.nativeToolsEnabled = true
        context.insert(assistant)
        try context.save()

        let controller = app.selectAssistant(assistant, context: context)
        controller.runtimeOverride = runtime

        defer {
            app.tasks.cancelAll(for: assistant.id)
            app.tasks.clearFinished(for: assistant.id)
            app.schedules.deleteSchedules(forAssistant: assistant.id, context: context)
            app.tasks.runtimeOverride = nil
            app.speakResponses = previousSpeak
            app.backgroundProcessing = previousBG
            app.openConversationRequest = nil
            controller.runtimeOverride = nil
            app.endConversation()
            context.delete(assistant)
            try? context.save()
            if let previousAssistant, previousAssistant.modelContext != nil, !previousAssistant.isDeleted {
                _ = app.selectAssistant(previousAssistant, context: context)
            }
            runtime.shutdown()
        }

        func waitUntil(timeout: Duration = .seconds(15), _ description: String, condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now.advanced(by: timeout)
            while !condition() {
                if ContinuousClock.now >= deadline { throw SelfTestError("Timed out waiting for: \(description)") }
                try await Task.sleep(for: .milliseconds(40))
            }
        }

        // Ask the assistant to schedule a daily tech news check.
        controller.send("Every day at 8am give me tech news about AI")
        try await waitUntil("foreground schedule confirmation") {
            controller.phase == .idle && controller.messages.count >= 2
        }

        let ownerID = assistant.id
        let fetched = (try? context.fetch(FetchDescriptor<ScheduledTask>(predicate: #Predicate { $0.assistantID == ownerID }))) ?? []
        guard let dailySchedule = fetched.first(where: { $0.title == "Daily AI tech news" }) else {
            throw SelfTestError("Agent did not persist ScheduledTask; messages=\(controller.messages.map(\.text))")
        }
        guard dailySchedule.kind == .daily, dailySchedule.hour == 8, dailySchedule.minute == 0,
              dailySchedule.enabled, dailySchedule.conversationID == controller.conversation.id,
              dailySchedule.nextRunAt != nil else {
            throw SelfTestError("Schedule fields mismatch: kind=\(dailySchedule.kind) \(dailySchedule.hour):\(dailySchedule.minute)")
        }

        // Trigger the scheduled task now (simulating a due run / BGAppRefreshTask) and verify update lands in chat.
        guard let runTask = app.schedules.runNow(dailySchedule, app: app, context: context) else {
            throw SelfTestError("runNow returned nil")
        }
        await app.tasks.waitForCompletion(of: runTask.id)
        try await waitUntil("scheduled update delivered to chat") {
            dailySchedule.runCount == 1 && controller.messages.count >= 3
        }
        guard dailySchedule.lastRunSummary.contains("Core ML"),
              controller.messages[2].backgroundTaskTitle == "Daily AI tech news",
              controller.messages[2].text.contains("Core ML"),
              dailySchedule.nextRunAt.map({ $0 > Date() }) == true else {
            throw SelfTestError("Scheduled run result mismatch: summary=\(dailySchedule.lastRunSummary)")
        }

        // Verify deep-link tap routing for `.openResult` (opens agent + reads response in assistant's voice)
        // and `.runDue` (runs a due one-shot schedule and auto-disables it).
        let deliveredMessage = controller.messages[2]
        app.openConversationRequest = nil
        app.schedules.handleNotificationRoute(
            NotificationRoute(assistantID: assistant.id, conversationID: controller.conversation.id,
                              scheduleID: dailySchedule.id, messageID: deliveredMessage.id,
                              appShortID: "xyz789", action: .openResult),
            app: app, context: context
        )
        guard app.openConversationRequest?.assistantID == assistant.id,
              app.openConversationRequest?.conversationID == controller.conversation.id,
              app.openConversationRequest?.appShortID == "xyz789",
              app.openConversationRequest?.speakResponse == true,
              app.openConversationRequest?.speakMessageID == deliveredMessage.id else {
            throw SelfTestError("openResult deep link did not request voice playback: \(String(describing: app.openConversationRequest))")
        }
        controller.speakResponseFromDeepLink(messageID: app.openConversationRequest?.speakMessageID)
        guard controller.phase == .speaking, controller.speakingMessageID == deliveredMessage.id else {
            throw SelfTestError("Deep-link playback did not enter speaking state: phase=\(controller.phase)")
        }
        try await waitUntil(timeout: .seconds(10), "deep-link audio synthesis started playing") {
            app.audio.isPlaying || controller.phase == .idle
        }
        controller.stopEverything()

        let oneShot = ScheduledTask(
            title: "Flight price check",
            prompt: "SCHEDULE_ONESHOT_CHECK: Check flight prices to Tokyo.",
            kind: .once,
            oneShotDate: Date().addingTimeInterval(-30),
            assistantID: assistant.id,
            conversationID: controller.conversation.id,
            enabled: true,
            notifyOnComplete: false
        )
        context.insert(oneShot)
        try context.save()
        app.schedules.handleNotificationRoute(
            NotificationRoute(assistantID: assistant.id, conversationID: controller.conversation.id,
                              scheduleID: oneShot.id, action: .runDue),
            app: app, context: context
        )
        try await waitUntil("one-shot deep-link run completed and disabled") {
            oneShot.runCount == 1 && !oneShot.enabled && oneShot.nextRunAt == nil
                && oneShot.lastRunSummary.contains("Tokyo")
        }
        controller.stopEverything()

        // Verify ScheduleToolbox update (pause/edit) and delete.
        let toolbox = ScheduleToolbox(assistant: assistant, conversationID: controller.conversation.id, app: app, context: context)
        _ = try await toolbox.updateScheduledTask(#"{"id":"\#(dailySchedule.shortID)","time":"09:15","enabled":false}"#)
        guard !dailySchedule.enabled, dailySchedule.hour == 9, dailySchedule.minute == 15, dailySchedule.nextRunAt == nil else {
            throw SelfTestError("updateScheduledTask failed")
        }
        _ = try await toolbox.deleteScheduledTask(#"{"id":"\#(dailySchedule.shortID)"}"#)
        let remaining = (try? context.fetch(FetchDescriptor<ScheduledTask>(predicate: #Predicate { $0.assistantID == ownerID }))) ?? []
        guard !remaining.contains(where: { $0.id == dailySchedule.id }) else {
            throw SelfTestError("deleteScheduledTask did not remove task")
        }

        return "Date math & notification routes ok; agent created daily 8am schedule & ran into chat ok; deep-link openResult + runDue one-shot ok; update/delete ok"
    }

    /// End-to-end check for clean single-speaker voice grabbing and background cloning:
    /// 1) DSP accepts clean solo speech (real SystemSpeech waveform),
    /// 2) DSP rejects continuous background noise/music and multi-speaker pitch shifts,
    /// 3) Foreground delegates voice grab to background worker -> worker rejects noisy clip -> retries clean clip ->
    ///    clones voice, saves VoiceProfile + reference WAV, switches assistant.voiceID, and reports back!
    private static func checkBackgroundVoiceCloning(mockBase: String, app: AppModel, context: ModelContext) async throws -> String {
        // 1. Clean solo speech (real SystemSpeech waveform) passes cleanliness & single-speaker gate.
        let speechA = await SystemSpeech.synthesize(
            "Hello there. This is a clean, quiet voice recording with natural pauses between sentences so it clones clearly.",
            language: "en"
        )
        let speechB = await SystemSpeech.synthesize(
            "Good afternoon. Everything sounds crisp and clear with no music or other voices in the background.",
            language: "en"
        )
        let realSolo = speechA + [Float](repeating: 0, count: 6_000) + speechB
        let cleanCandidates = try VoiceAudioProcessor.selectCleanCandidates(from: realSolo, sampleRate: Reverb.sampleRate, targetDuration: 10)
        guard let bestClean = cleanCandidates.first, bestClean.report.isAcceptable, bestClean.durationSeconds <= 19.6 else {
            throw SelfTestError("Clean solo speech was unexpectedly rejected")
        }

        // 2. Noisy / background-music audio is rejected.
        var noisy = [Float](repeating: 0, count: Int(Reverb.sampleRate * 8))
        var rng: UInt64 = 42
        for i in 0..<noisy.count {
            rng = rng &* 6364136223846793005 &+ 1442695040888963407
            let noise = Float(Int32(bitPattern: UInt32(truncatingIfNeeded: rng >> 32))) / Float(Int32.max)
            let t = Float(i) / Float(Reverb.sampleRate)
            noisy[i] = 0.22 * noise + 0.14 * sin(2 * .pi * 440 * t)
        }
        do {
            _ = try VoiceAudioProcessor.selectCleanCandidates(from: noisy, sampleRate: Reverb.sampleRate, targetDuration: 6)
            throw SelfTestError("Noisy/music clip was NOT rejected")
        } catch let err as ToolError where err.message.contains("Rejected clip") {}

        // 3. Multi-speaker clip (low male voice 105 Hz switching to high voice 275 Hz) is rejected.
        let sr = Int(Reverb.sampleRate)
        var twoSpeakers = [Float](repeating: 0, count: sr * 8)
        for i in 0..<twoSpeakers.count {
            let t = Float(i) / Float(sr)
            let cycle = t.truncatingRemainder(dividingBy: 1.0)
            let env: Float = cycle < 0.7 ? sin(.pi * (cycle / 0.7)) : 0
            let isSecondSpeaker = t >= 4.0
            let f0: Float = isSecondSpeaker ? 275 : 105
            let h2: Float = isSecondSpeaker ? 0.25 : 0.10
            twoSpeakers[i] = env * (0.28 * sin(2 * .pi * f0 * t) + h2 * sin(2 * .pi * f0 * 2 * t))
        }
        do {
            _ = try VoiceAudioProcessor.selectCleanCandidates(from: twoSpeakers, sampleRate: Reverb.sampleRate, targetDuration: 7)
            throw SelfTestError("Two-speaker clip was NOT rejected")
        } catch let err as ToolError where err.message.contains("Multiple speakers") || err.message.contains("Rejected clip") {}

        // 4. Full background agent flow: noisy clip rejected -> retries clean clip -> clones & switches assistant's voice!
        let runtime = PiRuntime(credentials: { fakeJWT }, options: .init(baseURLOverride: URL(string: mockBase + "/backend-api")))
        runtime.reattachIfNeeded()
        try await runtime.start()

        let previousSpeak = app.speakResponses
        let previousBG = app.backgroundProcessing
        let previousAssistant = app.activeConversation?.assistant
        app.speakResponses = false
        app.backgroundProcessing = true
        app.tasks.runtimeOverride = runtime

        // Lightweight deterministic test hooks so simulator self-test doesn't need the ~600 MB Whisper + Reverb encoder weights.
        VoiceToolbox.transcribeOverrideForTesting = { _ in
            DetailedTranscript(
                text: "Hello there, this is a clean narrator voice recording with natural pauses.",
                avgLogprob: -0.22,
                noSpeechProb: 0.03,
                containsBackgroundAudioMarker: false
            )
        }
        let cancelledCloneName = "Cancelled SelfTest " + UUID().uuidString
        VoiceToolbox.cloneOverrideForTesting = { name, samples, rate, transcript, language in
            // Model an encoder that finishes its work even after the surrounding task is cancelled.
            if name == cancelledCloneName { withUnsafeCurrentTask { $0?.cancel() } }
            let frames = max(25, min(480, Int(Double(samples.count) / rate * 25.0)))
            return ReverbVoice(
                name: name,
                language: language,
                transcript: transcript,
                frames: frames,
                duration: Double(frames) / 25.0,
                speechFrames: frames,
                codes: [Int](repeating: 42, count: 8 * frames)
            )
        }

        let assistant = Assistant(name: "VoiceGrabTest", systemPrompt: "You are a test assistant.")
        assistant.nativeToolsEnabled = true
        context.insert(assistant)
        try context.save()

        let controller = app.selectAssistant(assistant, context: context)
        controller.runtimeOverride = runtime
        var createdProfileID: UUID?

        defer {
            VoiceToolbox.transcribeOverrideForTesting = nil
            VoiceToolbox.cloneOverrideForTesting = nil
            app.tasks.cancelAll(for: assistant.id)
            app.tasks.clearFinished(for: assistant.id)
            app.tasks.runtimeOverride = nil
            app.speakResponses = previousSpeak
            app.backgroundProcessing = previousBG
            controller.runtimeOverride = nil
            app.endConversation()
            if let pid = createdProfileID,
               let profile = (try? context.fetch(FetchDescriptor<VoiceProfile>(predicate: #Predicate { $0.id == pid })))?.first {
                if let file = profile.referenceAudioFile {
                    try? FileManager.default.removeItem(at: VoiceService.customVoicesDirectory.appending(path: file))
                }
                context.delete(profile)
            }
            context.delete(assistant)
            try? context.save()
            if let previousAssistant, previousAssistant.modelContext != nil, !previousAssistant.isDeleted {
                _ = app.selectAssistant(previousAssistant, context: context)
            }
            runtime.shutdown()
        }

        func waitUntil(timeout: Duration = .seconds(15), _ description: String, condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now.advanced(by: timeout)
            while !condition() {
                if ContinuousClock.now >= deadline { throw SelfTestError("Timed out waiting for: \(description)") }
                try await Task.sleep(for: .milliseconds(40))
            }
        }

        controller.send("Grab a clean narrator voice for yourself")
        try await waitUntil("foreground delegated voice clone") {
            controller.phase == .idle && controller.messages.count >= 2
        }
        guard let bgTask = app.tasks.tasks(for: assistant.id).first(where: { $0.kind == .voice }) else {
            throw SelfTestError("Voice clone task not started in background")
        }

        try await waitUntil("background voice clone completed and delivered") {
            bgTask.status == .completed && bgTask.isDelivered && controller.messages.count >= 3
        }
        guard bgTask.clonedVoiceName == "Clean Narrator" else {
            throw SelfTestError("Unexpected clonedVoiceName: \(bgTask.clonedVoiceName)")
        }
        guard let newVoiceID = assistant.voiceID else {
            throw SelfTestError("Assistant voiceID was not updated")
        }
        createdProfileID = newVoiceID
        let savedProfile = (try? context.fetch(FetchDescriptor<VoiceProfile>(predicate: #Predicate { $0.id == newVoiceID })))?.first
        guard let savedProfile, savedProfile.name == "Clean Narrator", !savedProfile.isPreset,
              savedProfile.durationSeconds >= 3, savedProfile.durationSeconds <= 20,
              let refFile = savedProfile.referenceAudioFile,
              FileManager.default.fileExists(atPath: VoiceService.customVoicesDirectory.appending(path: refFile).path) else {
            throw SelfTestError("Cloned VoiceProfile or reference WAV missing")
        }
        // Verify the noisy first attempt was rejected and retried cleanly (2 clone_voice_from_url calls: 1 error + 1 success).
        let cloneCalls = bgTask.tools.filter { $0.name == "clone_voice_from_url" }
        guard cloneCalls.count == 2, cloneCalls[0].isError, !cloneCalls[1].isError else {
            throw SelfTestError("Expected noisy clip rejection + clean retry; calls=\(cloneCalls)")
        }

        let voices = VoiceToolbox(assistant: assistant, app: app, context: context)
        let cancelled = Task {
            try await voices.cloneVoiceFromURL(#"{"url":"\#(mockBase)/voice-clean.wav","name":"\#(cancelledCloneName)","apply_to_assistant":true}"#)
        }
        do {
            _ = try await cancelled.value
            throw SelfTestError("The cancelled clone completed")
        } catch is CancellationError {}
        guard assistant.voiceID == newVoiceID, !voices.voices.contains(where: { $0.name == cancelledCloneName }) else {
            throw SelfTestError("The cancelled clone changed the voice library or assistant voice")
        }

        return "DSP clean/noisy/multi-speaker gates ok (\(String(format: "%.1fs", bestClean.durationSeconds)) solo passed); background worker rejected noisy clip, cloned clean clip, saved VoiceProfile + WAV, and switched assistant voice ok"
    }

    private static func write(_ stages: [Stage], done: Bool) {
        struct Report: Codable { var done: Bool; var stages: [Stage] }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(Report(done: done, stages: stages)) {
            let filename = canvasOnly ? "canvas-selftest.json"
                : navigationOnly ? "navigation-selftest.json"
                : backgroundOnly ? "background-selftest.json"
                : scheduleOnly ? "schedule-selftest.json"
                : voiceCloneOnly ? "voiceclone-selftest.json"
                : "selftest.json"
            try? data.write(to: URL.documentsDirectory.appending(path: filename), options: .atomic)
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
