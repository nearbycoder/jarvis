import Foundation
import WebKit
import os
#if canImport(UIKit)
import UIKit
#endif

/// Hosts the Pi agent harness (pi-agent-core + pi-ai + pi-mcp, bundled from `PiRuntime/`) in a
/// hidden WKWebView and exposes it to Swift.
///
/// * LLM calls go to the ChatGPT subscription backend through pi's `openai-codex` provider. The
///   access token comes from `credentials` on every request (Keychain + refresh stay native).
/// * Every HTTP request pi makes (LLM, MCP) is executed by `URLSession` via `PiFetchProxy`.
/// * Native Swift tools and remote MCP servers are attached per session.
@MainActor
final class PiRuntime: NSObject {
    struct Options: Sendable {
        /// Debug/testing only: overrides the Codex backend base URL (default `https://chatgpt.com/backend-api`).
        var baseURLOverride: URL?
        /// Bundle containing the `Pi` folder reference (`index.html`, `pi-runtime.js`).
        var bundle: Bundle = .main
        /// Directory with `index.html`; defaults to `<bundle>/Pi`.
        var resourceDirectory: URL?
        var startTimeout: Duration = .seconds(20)

        init(baseURLOverride: URL? = nil, bundle: Bundle = .main, resourceDirectory: URL? = nil) {
            self.baseURLOverride = baseURLOverride
            self.bundle = bundle
            self.resourceDirectory = resourceDirectory
        }
    }

    static let logger = Logger(subsystem: "app.jarvis", category: "PiRuntime")

    private let credentials: @Sendable () async throws -> String
    private let options: Options
    private var webView: WKWebView?
    private let fetchProxy = PiFetchProxy()
    private var readyWaiters: [CheckedContinuation<Void, Error>] = []
    private var isReady = false
    private var startTask: Task<Void, Error>?
    fileprivate var sessions: [String: PiSession] = [:]

    /// Optional sink for runtime log lines (e.g. to surface in a debug console).
    var logHandler: ((String, String) -> Void)?

    init(credentials: @escaping @Sendable () async throws -> String, options: Options = Options()) {
        self.credentials = credentials
        self.options = options
        super.init()
        fetchProxy.onChunk = { [weak self] id, data in
            // Base64 uses only [A-Za-z0-9+/=], so it needs no JSON escaping (avoids JSONSerialization + `\/` overhead per SSE chunk).
            self?.evaluate("jarvis.__fetchChunk(\(Self.jsString(id)),\"\(data.base64EncodedString())\")")
        }
        fetchProxy.onEnd = { [weak self] id in
            self?.evaluate("jarvis.__fetchEnd(\(Self.jsString(id)))")
        }
        fetchProxy.onError = { [weak self] id, message in
            self?.evaluate("jarvis.__fetchError(\(Self.jsString(id)), \(Self.jsString(message)))")
        }
    }

    // MARK: Lifecycle

    /// Loads the runtime (idempotent). Safe to call again after the web process was terminated.
    func start() async throws {
        if isReady { return }
        if let startTask { return try await startTask.value }
        let task = Task { try await self.performStart() }
        startTask = task
        defer { startTask = nil }
        try await task.value
    }

    private func performStart() async throws {
        let directory = options.resourceDirectory
            ?? options.bundle.url(forResource: "Pi", withExtension: nil)
        guard let directory, FileManager.default.fileExists(atPath: directory.appendingPathComponent("index.html").path)
        else { throw PiRuntimeError.bundleMissing }

        let scriptURL = directory.appendingPathComponent("pi-runtime.js")
        guard let script = await Task.detached(priority: .userInitiated, operation: {
            try? String(contentsOf: scriptURL, encoding: .utf8)
        }).value else { throw PiRuntimeError.bundleMissing }

        tearDownWebView()
        let webView = makeWebView(runtimeScript: script)
        self.webView = webView
        webView.loadFileURL(directory.appendingPathComponent("index.html"), allowingReadAccessTo: directory)

        let timeout = options.startTimeout
        let timer = Task { [weak self] in
            try await Task.sleep(for: timeout)
            self?.failReadyWaiters(PiRuntimeError.startTimedOut)
        }
        defer { timer.cancel() }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            readyWaiters.append(continuation)
        }

        var initOptions: [String: Any] = [:]
        if let base = options.baseURLOverride { initOptions["baseUrl"] = base.absoluteString }
        _ = try await call("return await jarvis.init(options)", ["options": initOptions])
        isReady = true
        Self.logger.info("Pi runtime ready")
    }

    private func makeWebView(runtimeScript: String) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.preferences.inactiveSchedulingPolicy = .none
        let controller = WKUserContentController()
        controller.addScriptMessageHandler(WeakReplyHandler(self), contentWorld: .page, name: "jarvis")
        // Surface load-time script errors (before the bundle installs its own handlers).
        controller.addUserScript(WKUserScript(source: """
            window.addEventListener('error', function (e) {
              try { window.webkit.messageHandlers.jarvis.postMessage({op: 'log', level: 'error',
                message: 'Script error: ' + e.message + ' @' + e.filename + ':' + e.lineno}); } catch (_) {}
            });
            """, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        controller.addUserScript(WKUserScript(source: runtimeScript, injectionTime: .atDocumentEnd, forMainFrameOnly: true))
        config.userContentController = controller
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 1, height: 1), configuration: config)
        webView.navigationDelegate = self
        #if DEBUG
        webView.isInspectable = true
        #endif
        attachHidden(webView)
        return webView
    }

    /// Keeps the web view in a window (invisible) so WebKit never suspends its JS.
    private func attachHidden(_ webView: WKWebView) {
        #if canImport(UIKit)
        webView.alpha = 0.01
        webView.isUserInteractionEnabled = false
        webView.accessibilityElementsHidden = true
        let window = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first { $0.isKeyWindow } ?? UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }.first?.windows.first
        if let window {
            window.insertSubview(webView, at: 0)
        }
        #endif
    }

    /// Re-attaches the hidden web view (call when the app's key window changes, e.g. new scene).
    func reattachIfNeeded() {
        #if canImport(UIKit)
        if let webView, webView.window == nil { attachHidden(webView) }
        #endif
    }

    private func tearDownWebView() {
        guard let webView else { return }
        webView.configuration.userContentController.removeAllScriptMessageHandlers()
        webView.navigationDelegate = nil
        webView.stopLoading()
        #if canImport(UIKit)
        webView.removeFromSuperview()
        #endif
        self.webView = nil
    }

    func shutdown() {
        for session in sessions.values { session.runtimeTerminated(PiRuntimeError.sessionClosed) }
        sessions.removeAll()
        tearDownWebView()
        fetchProxy.invalidate()
        isReady = false
    }

    private func failReadyWaiters(_ error: Error) {
        let waiters = readyWaiters
        readyWaiters.removeAll()
        waiters.forEach { $0.resume(throwing: error) }
    }

    private func handleTermination() {
        Self.logger.error("Pi web content process terminated")
        isReady = false
        failReadyWaiters(PiRuntimeError.webProcessTerminated)
        for session in sessions.values { session.runtimeTerminated(PiRuntimeError.webProcessTerminated) }
        sessions.removeAll()
        tearDownWebView()
    }

    // MARK: Public API

    func availableModels() async throws -> [PiModelInfo] {
        try await start()
        let result = try await call("return await jarvis.listModels()")
        let data = try JSONSerialization.data(withJSONObject: result ?? [])
        return try JSONDecoder().decode([PiModelInfo].self, from: data)
    }

    func makeSession(_ config: PiSessionConfig) async throws -> PiSession {
        try await start()
        let session = PiSession(id: config.id, runtime: self, tools: config.nativeTools)
        sessions[config.id] = session
        do {
            let result = try await call("return await jarvis.createSession(config)", ["config": config.bridgeObject()])
            let dict = result as? [String: Any]
            session.toolNames = dict?["tools"] as? [String] ?? []
            session.warnings = dict?["warnings"] as? [String] ?? []
        } catch {
            sessions[config.id] = nil
            throw error
        }
        return session
    }

    /// Connects to an MCP server and returns its tool names (for "Test connection").
    func probeMCPServer(_ server: MCPServerConfig) async throws -> [String] {
        try await probeMCPTools(server).map(\.name)
    }

    /// Connects to an MCP server and lists its tools (name + description).
    func probeMCPTools(_ server: MCPServerConfig) async throws -> [(name: String, description: String)] {
        try await start()
        let result = try await call("return await jarvis.probeMcp(server)", ["server": server.bridgeObject()])
        guard let items = result as? [Any] else { return [] }
        return items.compactMap { item in
            if let name = item as? String { return (name, "") }
            guard let dict = item as? [String: Any], let name = dict["name"] as? String else { return nil }
            return (name, dict["description"] as? String ?? "")
        }
    }

    // MARK: Session plumbing (used by PiSession)

    func prompt(sessionID: String, turn: Int, text: String) async throws {
        _ = try await call("return await jarvis.prompt(args)", ["args": ["sessionId": sessionID, "turn": turn, "text": text]])
    }

    func updateSections(sessionID: String, sections: [String: String]) async throws {
        _ = try await call("return jarvis.updateSections(args)", ["args": ["sessionId": sessionID, "sections": sections]])
    }

    func abort(sessionID: String, turn: Int) {
        Task { _ = try? await call("return jarvis.abort(args)", ["args": ["sessionId": sessionID, "turn": turn]]) }
    }

    func close(sessionID: String) {
        sessions[sessionID] = nil
        guard isReady else { return }
        Task { _ = try? await call("return await jarvis.closeSession(args)", ["args": ["sessionId": sessionID]]) }
    }

    // MARK: JS helpers

    @discardableResult
    private func call(_ body: String, _ arguments: [String: Any] = [:]) async throws -> Any? {
        guard let webView else { throw PiRuntimeError.notStarted }
        do {
            return try await webView.callAsyncJavaScript(body, arguments: arguments, in: nil, contentWorld: .page)
        } catch {
            let ns = error as NSError
            let message = (ns.userInfo["WKJavaScriptExceptionMessage"] as? String) ?? ns.localizedDescription
            throw PiRuntimeError.javaScript(message)
        }
    }

    private func evaluate(_ script: String) {
        webView?.evaluateJavaScript(script, in: nil, in: .page) { _ in }
    }

    private static func jsString(_ value: String) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: [value])) ?? Data("[\"\"]".utf8)
        let array = String(decoding: data, as: UTF8.self)
        return String(array.dropFirst().dropLast())
    }

    // MARK: Bridge messages

    fileprivate func handle(message body: Any, reply: @escaping @MainActor (Any?, String?) -> Void) {
        guard let dict = body as? [String: Any], let op = dict["op"] as? String else {
            reply(nil, "Malformed bridge message")
            return
        }
        switch op {
        case "ready":
            let waiters = readyWaiters
            readyWaiters.removeAll()
            waiters.forEach { $0.resume() }
            reply(true, nil)

        case "log":
            let level = dict["level"] as? String ?? "info"
            let text = dict["message"] as? String ?? ""
            switch level {
            case "error": Self.logger.error("[pi] \(text, privacy: .public)")
            case "warn": Self.logger.warning("[pi] \(text, privacy: .public)")
            default: Self.logger.debug("[pi] \(text, privacy: .public)")
            }
            logHandler?(level, text)
            reply(nil, nil)

        case "token":
            let credentials = self.credentials
            Task {
                do {
                    let token = try await credentials()
                    reply(token, nil)
                } catch {
                    reply(nil, "Not signed in to ChatGPT: \(error.localizedDescription)")
                }
            }

        case "event":
            reply(nil, nil)
            guard let sid = dict["sessionId"] as? String,
                  let turn = dict["turn"] as? Int,
                  let eventDict = dict["event"] as? [String: Any],
                  let event = PiEvent(bridge: eventDict) else { return }
            sessions[sid]?.receive(event, turn: turn)

        case "tool":
            guard let sid = dict["sessionId"] as? String, let session = sessions[sid],
                  let callID = dict["callId"] as? String, let turn = dict["turn"] as? Int,
                  let name = dict["name"] as? String else {
                reply(nil, "Malformed tool call")
                return
            }
            session.runTool(name, arguments: dict["arguments"] as? String ?? "{}", callID: callID, turn: turn, reply: reply)

        case "toolAbort":
            if let sid = dict["sessionId"] as? String, let callID = dict["callId"] as? String, let turn = dict["turn"] as? Int {
                sessions[sid]?.cancelTool(callID, turn: turn)
            }
            reply(nil, nil)

        case "fetchStart":
            guard let id = dict["id"] as? String,
                  let urlString = dict["url"] as? String, let url = URL(string: urlString) else {
                reply(nil, "Invalid request")
                return
            }
            let method = dict["method"] as? String ?? "GET"
            let headers = (dict["headers"] as? [[String]] ?? []).compactMap { pair -> (String, String)? in
                pair.count == 2 ? (pair[0], pair[1]) : nil
            }
            let body = (dict["body"] as? String).flatMap { Data(base64Encoded: $0) }
            fetchProxy.start(id: id, url: url, method: method, headers: headers, body: body) { result in
                switch result {
                case .success(let head): reply(head.bridgeObject, nil)
                case .failure(let error): reply(nil, error.localizedDescription)
                }
            }

        case "fetchAbort":
            if let id = dict["id"] as? String { fetchProxy.cancel(id: id) }
            reply(nil, nil)

        default:
            reply(nil, "Unknown op \(op)")
        }
    }
}

extension PiRuntime: WKNavigationDelegate {
    nonisolated func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        MainActor.assumeIsolated { self.handleTermination() }
    }

    nonisolated func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        MainActor.assumeIsolated { Self.logger.error("Pi runtime navigation failed: \(error.localizedDescription)") }
    }
}

/// Breaks the WKUserContentController → handler retain cycle.
private final class WeakReplyHandler: NSObject, WKScriptMessageHandlerWithReply {
    weak var runtime: PiRuntime?

    init(_ runtime: PiRuntime) { self.runtime = runtime }

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage,
                               replyHandler: @escaping @MainActor @Sendable (Any?, String?) -> Void) {
        guard let runtime else {
            replyHandler(nil, "Runtime gone")
            return
        }
        runtime.handle(message: message.body) { value, error in replyHandler(value, error) }
    }
}

// MARK: - Session

/// One agent conversation inside the Pi runtime (system prompt, tools, MCP servers, history).
@MainActor
final class PiSession {
    let id: String
    /// Names of every tool available to the agent (native + MCP).
    fileprivate(set) var toolNames: [String] = []
    /// Non-fatal setup problems (e.g. an MCP server that could not be reached).
    fileprivate(set) var warnings: [String] = []

    private weak var runtime: PiRuntime?
    private let tools: [String: PiNativeTool]
    private var continuation: AsyncThrowingStream<PiEvent, Error>.Continuation?
    private var currentTurn = 0
    private var cancelledThrough = 0
    private var nativeCalls: [String: (turn: Int, task: Task<Void, Never>)] = [:]
    private var isClosed = false

    fileprivate init(id: String, runtime: PiRuntime, tools: [PiNativeTool]) {
        self.id = id
        self.runtime = runtime
        self.tools = Dictionary(tools.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
    }

    /// Sends a user message. The stream yields agent progress and finishes after `.agentEnd`.
    /// Sending while a run is active steers that run; the new stream replaces the old one.
    func send(_ text: String) -> AsyncThrowingStream<PiEvent, Error> {
        let (stream, continuation) = AsyncThrowingStream<PiEvent, Error>.makeStream()
        guard !isClosed, let runtime else {
            continuation.finish(throwing: PiRuntimeError.sessionClosed)
            return stream
        }
        self.continuation?.finish()
        currentTurn += 1
        let turn = currentTurn
        self.continuation = continuation
        continuation.onTermination = { [weak self] termination in
            if case .cancelled = termination {
                Task { @MainActor in
                    if self?.currentTurn == turn { self?.abort() }
                }
            }
        }
        let sid = id
        Task {
            guard !isClosed, currentTurn == turn, turn > cancelledThrough else { return }
            do {
                try await runtime.prompt(sessionID: sid, turn: turn, text: text)
            } catch {
                continuation.finish(throwing: error)
            }
        }
        return stream
    }

    /// Replaces named prompt sections (e.g. memory, skills) without losing the conversation.
    func updateSections(_ sections: [String: String]) async throws {
        guard !isClosed, let runtime else { throw PiRuntimeError.sessionClosed }
        try await runtime.updateSections(sessionID: id, sections: sections)
    }

    func abort() {
        guard !isClosed, currentTurn > cancelledThrough else { return }
        cancelledThrough = currentTurn
        cancelNativeCalls()
        runtime?.abort(sessionID: id, turn: currentTurn)
        receive(.agentEnd, turn: currentTurn)
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        cancelNativeCalls()
        continuation?.finish()
        continuation = nil
        runtime?.close(sessionID: id)
    }

    fileprivate func runTool(_ name: String, arguments: String, callID: String, turn: Int,
                             reply: @escaping @MainActor (Any?, String?) -> Void) {
        guard !isClosed, turn > cancelledThrough else { reply(nil, "Tool cancelled"); return }
        guard let tool = tools[name] else {
            reply(["output": "Unknown tool \(name)", "isError": true], nil)
            return
        }
        guard nativeCalls[callID] == nil else { reply(nil, "Duplicate active tool call"); return }
        let task = Task { [weak self] in
            defer { self?.nativeCalls.removeValue(forKey: callID) }
            do {
                try Task.checkCancellation()
                let output = try await tool.handler(arguments)
                try Task.checkCancellation()
                reply(["output": output, "isError": false], nil)
            } catch {
                reply(["output": error.localizedDescription, "isError": true], nil)
            }
        }
        nativeCalls[callID] = (turn, task)
    }

    fileprivate func cancelTool(_ callID: String, turn: Int) {
        if let call = nativeCalls[callID], call.turn == turn { call.task.cancel() }
    }

    private func cancelNativeCalls() {
        for call in nativeCalls.values { call.task.cancel() }
    }

    fileprivate func receive(_ event: PiEvent, turn: Int) {
        guard turn == currentTurn, let continuation else { return }
        continuation.yield(event)
        if event == .agentEnd {
            continuation.finish()
            self.continuation = nil
        }
    }

    fileprivate func runtimeTerminated(_ error: Error) {
        isClosed = true
        cancelNativeCalls()
        continuation?.finish(throwing: error)
        continuation = nil
    }
}
