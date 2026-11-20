import Foundation
import Network

/// Minimal HTTP server bound to the loopback interface that catches the OAuth redirect
/// `http://localhost:<port>/auth/callback?code=…&state=…` while the system browser sheet is open.
final class LoopbackServer: @unchecked Sendable {
    struct Callback: Sendable { let code: String; let state: String }

    private let queue = DispatchQueue(label: "dev.jarvis.loopback")
    private let lock = NSLock()
    private var listener: NWListener?
    private var continuation: CheckedContinuation<Callback, Error>?
    private var pendingResult: Result<Callback, Error>?
    private(set) var port: UInt16 = 0
    private let ports: [UInt16]
    private let callbackPath: String

    /// - Parameters:
    ///   - ports: Candidate ports, tried in order (they must match the registered redirect URIs).
    ///   - callbackPath: Path of the redirect URI.
    init(ports: [UInt16] = CodexOAuth.loopbackPorts, callbackPath: String = "/auth/callback") {
        self.ports = ports
        self.callbackPath = callbackPath
    }

    /// Starts on the first free registered port.
    func start() async throws {
        for candidate in ports {
            if (try? await start(port: candidate)) != nil { port = candidate; return }
        }
        throw AuthError.loopbackUnavailable
    }

    private func start(port: UInt16) async throws {
        let params = NWParameters.tcp
        params.requiredInterfaceType = .loopback
        params.allowLocalEndpointReuse = true
        let listener = try NWListener(using: params, on: NWEndpoint.Port(rawValue: port)!)
        listener.newConnectionHandler = { [weak self] conn in self?.handle(conn) }
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let once = OnceFlag()
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready: if once.fire() { cont.resume() }
                case .failed(let error): if once.fire() { cont.resume(throwing: error) }
                case .cancelled: if once.fire() { cont.resume(throwing: AuthError.loopbackUnavailable) }
                default: break
                }
            }
            listener.start(queue: queue)
        }
        lock.withLock { self.listener = listener }
    }

    func waitForCallback() async throws -> Callback {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                lock.lock()
                if let result = pendingResult {
                    lock.unlock()
                    cont.resume(with: result)
                } else {
                    continuation = cont
                    lock.unlock()
                }
            }
        } onCancel: {
            self.finish(.failure(AuthError.cancelled))
        }
    }

    /// Ends a pending `waitForCallback()` (e.g. the user closed the browser sheet).
    func cancel() {
        finish(.failure(AuthError.cancelled))
    }

    func stop() {
        lock.withLock {
            listener?.cancel()
            listener = nil
        }
    }

    private func finish(_ result: Result<Callback, Error>) {
        lock.lock()
        let cont = continuation
        continuation = nil
        if cont == nil, pendingResult == nil { pendingResult = result }
        lock.unlock()
        cont?.resume(with: result)
    }

    private func handle(_ connection: NWConnection) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] data, _, _, _ in
            guard let self else { connection.cancel(); return }
            let request = data.map { String(decoding: $0, as: UTF8.self) } ?? ""
            let firstLine = request.split(separator: "\r\n").first ?? ""
            let parts = firstLine.split(separator: " ")
            let target = parts.count > 1 ? String(parts[1]) : "/"
            let components = URLComponents(string: "http://localhost\(target)")
            let items = components?.queryItems ?? []
            func value(_ name: String) -> String? { items.first { $0.name == name }?.value }

            guard components?.path == self.callbackPath else {
                self.respond(connection, status: "404 Not Found", body: "Not found", location: nil)
                return
            }
            if let error = value("error") {
                let message = value("error_description") ?? error
                self.respond(connection, status: "200 OK", body: Self.page("Sign-in failed", message), location: nil)
                self.finish(.failure(AuthError.invalidResponse(message)))
            } else if let code = value("code"), let state = value("state") {
                self.respond(connection, status: "302 Found", body: Self.page("Connected", "You can return to Jarvis."),
                             location: "\(CodexOAuth.appCallbackScheme)://done")
                self.finish(.success(Callback(code: code, state: state)))
            } else {
                self.respond(connection, status: "400 Bad Request", body: "Missing code", location: nil)
            }
        }
    }

    private func respond(_ connection: NWConnection, status: String, body: String, location: String?) {
        var head = "HTTP/1.1 \(status)\r\nContent-Type: text/html; charset=utf-8\r\nConnection: close\r\n"
        if let location { head += "Location: \(location)\r\n" }
        let bodyData = Data(body.utf8)
        head += "Content-Length: \(bodyData.count)\r\n\r\n"
        connection.send(content: Data(head.utf8) + bodyData, completion: .contentProcessed { _ in connection.cancel() })
    }

    private static func page(_ title: String, _ message: String) -> String {
        """
        <!doctype html><html><head><meta name="viewport" content="width=device-width,initial-scale=1">
        <title>\(title)</title><style>body{font:17px -apple-system;display:grid;place-items:center;height:90vh;
        text-align:center;color:#111}@media(prefers-color-scheme:dark){body{background:#000;color:#eee}}</style>
        </head><body><div><h2>\(title)</h2><p>\(message)</p></div></body></html>
        """
    }
}

/// Thread-safe "only once" flag.
final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    func fire() -> Bool { lock.withLock { if fired { return false }; fired = true; return true } }
}
