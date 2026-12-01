import Foundation
import Observation

/// Owns MCP server credentials (Keychain) and connection state.
///
/// - Header values (API keys, tokens) live in the Keychain, never in the SwiftData store.
/// - OAuth servers keep their client registration + tokens in the Keychain and are refreshed
///   automatically before a Pi session is created (single-flight per server).
@MainActor
@Observable
final class MCPService {
    enum Status: Equatable {
        case unknown
        case checking
        case connected(toolCount: Int)
        case needsSignIn
        case signingIn
        case failed(String)

        var label: String {
            switch self {
            case .unknown: "Not checked"
            case .checking: "Checking…"
            case .connected(let n): n == 1 ? "1 tool" : "\(n) tools"
            case .needsSignIn: "Sign in required"
            case .signingIn: "Signing in…"
            case .failed: "Can't connect"
            }
        }
    }

    struct ToolInfo: Identifiable, Hashable, Sendable {
        var name: String
        var description: String
        var id: String { name }
    }

    private(set) var status: [UUID: Status] = [:]
    private(set) var tools: [UUID: [ToolInfo]] = [:]

    @ObservationIgnored private let pi: PiRuntime
    @ObservationIgnored private let presentation = PresentationAnchorProvider()
    @ObservationIgnored private var refreshTasks: [UUID: Task<MCPOAuth.Tokens, Error>] = [:]
    /// In-memory Keychain cache (avoids repeated synchronous securityd IPC on the main actor).
    @ObservationIgnored private var headersCache: [UUID: [String: String]] = [:]
    @ObservationIgnored private var oauthCache: [UUID: OAuthState?] = [:]

    private static let keychainService = "dev.jarvis.assistant.mcp"

    init(pi: PiRuntime) {
        self.pi = pi
    }

    func status(of server: MCPServer) -> Status { status[server.id] ?? .unknown }

    // MARK: Secrets

    func headers(for server: MCPServer) -> [String: String] {
        if let cached = headersCache[server.id] { return cached }
        if let data = Keychain.load(account: "\(server.id).headers", service: Self.keychainService),
           let dict = try? JSONDecoder().decode([String: String].self, from: data) {
            headersCache[server.id] = dict
            return dict
        }
        // Migrate headers saved by earlier builds (plain SwiftData) into the Keychain.
        let legacy = server.headers
        if !legacy.isEmpty {
            setHeaders(legacy, for: server)
            server.headers = [:]
        } else {
            headersCache[server.id] = [:]
        }
        return legacy
    }

    func setHeaders(_ headers: [String: String], for server: MCPServer) {
        let clean = headers.filter { !$0.key.trimmingCharacters(in: .whitespaces).isEmpty }
        server.headerNames = clean.keys.sorted()
        headersCache[server.id] = clean
        if clean.isEmpty {
            Keychain.delete(account: "\(server.id).headers", service: Self.keychainService)
        } else if let data = try? JSONEncoder().encode(clean) {
            try? Keychain.save(data, account: "\(server.id).headers", service: Self.keychainService)
        }
    }

    private struct OAuthState: Codable {
        var registration: MCPOAuth.Registration
        var tokens: MCPOAuth.Tokens?
    }

    private func oauthState(_ id: UUID) -> OAuthState? {
        if let entry = oauthCache[id] { return entry }
        let decoded = Keychain.load(account: "\(id).oauth", service: Self.keychainService)
            .flatMap { try? JSONDecoder().decode(OAuthState.self, from: $0) }
        oauthCache[id] = .some(decoded)
        return decoded
    }

    private func saveOAuthState(_ state: OAuthState?, _ id: UUID) {
        oauthCache[id] = .some(state)
        if let state, let data = try? JSONEncoder().encode(state) {
            try? Keychain.save(data, account: "\(id).oauth", service: Self.keychainService)
        } else {
            Keychain.delete(account: "\(id).oauth", service: Self.keychainService)
        }
    }

    func isSignedIn(_ server: MCPServer) -> Bool { oauthState(server.id)?.tokens != nil }

    /// Removes every secret for a server (call before deleting it).
    func forget(_ server: MCPServer) {
        headersCache[server.id] = nil
        oauthCache[server.id] = nil
        Keychain.delete(account: "\(server.id).headers", service: Self.keychainService)
        Keychain.delete(account: "\(server.id).oauth", service: Self.keychainService)
        status[server.id] = nil
        tools[server.id] = nil
    }

    // MARK: Session configs

    /// The config handed to Pi: stored headers plus a fresh OAuth bearer token when signed in.
    func resolvedConfig(for server: MCPServer) async -> MCPServerConfig {
        var headers = headers(for: server)
        if server.usesOAuth {
            do {
                if let token = try await validAccessToken(for: server) {
                    headers["Authorization"] = "Bearer \(token)"
                }
            } catch {
                status[server.id] = .needsSignIn
            }
        }
        return MCPServerConfig(id: server.id.uuidString, name: server.name, url: server.url, headers: headers)
    }

    func resolvedConfigs(for servers: [MCPServer]) async -> [MCPServerConfig] {
        guard servers.count > 1 else {
            if let first = servers.first { return [await resolvedConfig(for: first)] }
            return []
        }
        // Resolve OAuth refreshes concurrently while preserving server order.
        let tasks = servers.map { server in Task { await self.resolvedConfig(for: server) } }
        var configs: [MCPServerConfig] = []
        configs.reserveCapacity(tasks.count)
        for task in tasks { configs.append(await task.value) }
        return configs
    }

    private func validAccessToken(for server: MCPServer) async throws -> String? {
        guard let state = oauthState(server.id), let tokens = state.tokens else { return nil }
        guard tokens.expiresSoon() else { return tokens.accessToken }
        if let inFlight = refreshTasks[server.id] { return try await inFlight.value.accessToken }
        let id = server.id
        let task = Task { try await MCPOAuth.refresh(state.registration, tokens: tokens) }
        refreshTasks[id] = task
        defer { refreshTasks[id] = nil }
        do {
            let fresh = try await task.value
            saveOAuthState(OAuthState(registration: state.registration, tokens: fresh), id)
            return fresh.accessToken
        } catch MCPAuthError.signInRequired {
            saveOAuthState(OAuthState(registration: state.registration, tokens: nil), id)
            throw MCPAuthError.signInRequired
        }
    }

    // MARK: Checking + sign-in

    /// Connects, lists tools and updates `status`. Detects servers that need OAuth.
    @discardableResult
    func check(_ server: MCPServer) async -> Status {
        status[server.id] = .checking
        let config = await resolvedConfig(for: server)
        guard let url = URL(string: config.url) else {
            status[server.id] = .failed("Invalid URL")
            return status[server.id]!
        }
        switch await Self.preflight(url: url, headers: config.headers) {
        case .needsAuth:
            status[server.id] = .needsSignIn
            if !server.usesOAuth, server.headerNames.isEmpty { server.usesOAuth = true }
        case .failed(let message):
            status[server.id] = .failed(message)
        case .ok:
            do {
                try await pi.start()
                let list = try await pi.probeMCPTools(config)
                tools[server.id] = list.map { ToolInfo(name: $0.name, description: $0.description) }
                status[server.id] = .connected(toolCount: list.count)
            } catch {
                status[server.id] = .failed(error.localizedDescription)
            }
        }
        return status[server.id]!
    }

    func checkAll(_ servers: [MCPServer]) async {
        // Concurrent checks on the main actor (SwiftData models aren't Sendable).
        let tasks = servers.filter(\.enabled).map { server in Task { _ = await self.check(server) } }
        for task in tasks { await task.value }
    }

    /// Runs the OAuth flow (discovery → registration → browser sign-in) and re-checks.
    func signIn(_ server: MCPServer) async throws {
        guard let url = URL(string: server.url) else { throw MCPAuthError.unsupported("Invalid URL") }
        status[server.id] = .signingIn
        do {
            var challenge = MCPOAuth.Challenge()
            if case .needsAuth(let c) = await Self.preflight(url: url, headers: [:]) { challenge = c }
            // Reuse this server's client registration (cleared whenever its URL changes).
            let registration: MCPOAuth.Registration
            if let existing = oauthState(server.id)?.registration {
                registration = existing
            } else {
                registration = try await MCPOAuth.register(serverURL: url, challenge: challenge)
            }
            let tokens = try await MCPOAuth.authorize(registration, presentation: presentation)
            saveOAuthState(OAuthState(registration: registration, tokens: tokens), server.id)
            server.usesOAuth = true
            await check(server)
        } catch {
            if case .signingIn = status[server.id] { status[server.id] = isSignedIn(server) ? .unknown : .needsSignIn }
            if case AuthError.cancelled = error { return }
            throw error
        }
    }

    /// Call when a server's URL changes: its OAuth client registration and tokens no longer apply.
    func resetAuthorization(_ server: MCPServer) {
        saveOAuthState(nil, server.id)
        status[server.id] = .unknown
        tools[server.id] = nil
    }

    func signOut(_ server: MCPServer) {
        if let state = oauthState(server.id) {
            saveOAuthState(OAuthState(registration: state.registration, tokens: nil), server.id)
        }
        status[server.id] = .needsSignIn
        tools[server.id] = nil
    }

    #if DEBUG
    /// Self-test hook: seeds OAuth state as if the browser sign-in had completed.
    func installOAuthForTesting(_ registration: MCPOAuth.Registration, tokens: MCPOAuth.Tokens, for server: MCPServer) {
        saveOAuthState(OAuthState(registration: registration, tokens: tokens), server.id)
    }
    #endif

    // MARK: Preflight

    enum Preflight: Equatable {
        case ok
        case needsAuth(MCPOAuth.Challenge)
        case failed(String)
    }

    /// Sends an MCP `initialize` to classify the server: reachable, needs OAuth, or broken.
    static func preflight(url: URL, headers: [String: String]) async -> Preflight {
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        request.setValue("2025-11-25", forHTTPHeaderField: "MCP-Protocol-Version")
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
        request.httpBody = Data(#"{"jsonrpc":"2.0","id":0,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"Jarvis","version":"1.0"}}}"#.utf8)
        do {
            let (bytes, response) = try await MCPOAuth.session.bytes(for: request)
            bytes.task.cancel() // we only need the status line + headers (SSE bodies stay open)
            guard let http = response as? HTTPURLResponse else { return .failed("No response") }
            switch http.statusCode {
            case 200..<300: return .ok
            case 401, 403:
                let header = http.value(forHTTPHeaderField: "WWW-Authenticate") ?? ""
                if http.statusCode == 401 || header.localizedCaseInsensitiveContains("bearer") {
                    return .needsAuth(MCPOAuth.Challenge(wwwAuthenticate: header))
                }
                return .failed("Access denied (HTTP 403). Check the server's token or permissions.")
            case 404: return .failed("No MCP endpoint at this URL (HTTP 404).")
            case 405: return .failed("This URL doesn't accept MCP Streamable HTTP requests (HTTP 405). Legacy SSE-only servers aren't supported.")
            default: return .failed("The server responded with HTTP \(http.statusCode).")
            }
        } catch {
            return .failed(error.localizedDescription)
        }
    }
}
