import Foundation

/// Executes the Pi runtime's HTTP requests with URLSession and streams response bodies back
/// into WebKit. Delegate callbacks run on the main queue so chunks are delivered in order.
@MainActor
final class PiFetchProxy: NSObject {
    struct Head: Sendable {
        var status: Int
        var statusText: String
        var headers: [[String]]

        var bridgeObject: [String: Any] { ["status": status, "statusText": statusText, "headers": headers] }
    }

    /// Body callbacks: chunk(id, data), end(id), failure(id, message).
    var onChunk: ((String, Data) -> Void)?
    var onEnd: ((String) -> Void)?
    var onError: ((String, String) -> Void)?

    private var session: URLSession!
    private var tasks: [Int: Entry] = [:]
    private var idToTask: [String: Int] = [:]

    private final class Entry {
        let id: String
        let task: URLSessionDataTask
        var head: CheckedContinuation<Head, Error>?
        init(id: String, task: URLSessionDataTask, head: CheckedContinuation<Head, Error>) {
            self.id = id
            self.task = task
            self.head = head
        }
    }

    override init() {
        super.init()
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 600
        config.timeoutIntervalForResource = 3600
        config.waitsForConnectivity = false
        config.httpCookieStorage = nil
        config.urlCache = nil
        session = URLSession(configuration: config, delegate: self, delegateQueue: .main)
    }

    func invalidate() {
        session.invalidateAndCancel()
        for entry in tasks.values { entry.head?.resume(throwing: CancellationError()) }
        tasks.removeAll()
        idToTask.removeAll()
    }

    /// Starts a request and resolves once response headers arrive. The body follows via callbacks.
    func start(id: String, url: URL, method: String, headers: [(String, String)], body: Data?) async throws -> Head {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = 600
        for (key, value) in headers {
            // URLSession manages these itself.
            switch key.lowercased() {
            case "content-length", "host", "connection", "accept-encoding": continue
            default: request.addValue(value, forHTTPHeaderField: key)
            }
        }
        if let body, !body.isEmpty { request.httpBody = body }
        let task = session.dataTask(with: request)
        return try await withCheckedThrowingContinuation { continuation in
            tasks[task.taskIdentifier] = Entry(id: id, task: task, head: continuation)
            idToTask[id] = task.taskIdentifier
            task.resume()
        }
    }

    func cancel(id: String) {
        guard let identifier = idToTask.removeValue(forKey: id) else { return }
        if let entry = tasks.removeValue(forKey: identifier) {
            entry.task.cancel()
            entry.head?.resume(throwing: CancellationError())
            entry.head = nil
        }
    }

    // MARK: delegate handling (main queue)

    fileprivate func didReceive(response: URLResponse, taskID: Int) {
        guard let entry = tasks[taskID] else { return }
        let http = response as? HTTPURLResponse
        let status = http?.statusCode ?? 200
        var headers: [[String]] = []
        for (key, value) in http?.allHeaderFields ?? [:] {
            let k = String(describing: key)
            // Bodies are already decoded by URLSession; lengths no longer match.
            if ["content-encoding", "content-length", "transfer-encoding"].contains(k.lowercased()) { continue }
            headers.append([k, String(describing: value)])
        }
        let head = Head(status: status,
                        statusText: HTTPURLResponse.localizedString(forStatusCode: status),
                        headers: headers)
        entry.head?.resume(returning: head)
        entry.head = nil
    }

    fileprivate func didReceive(data: Data, taskID: Int) {
        guard let entry = tasks[taskID] else { return }
        onChunk?(entry.id, data)
    }

    fileprivate func didComplete(taskID: Int, error: Error?) {
        guard let entry = tasks.removeValue(forKey: taskID) else { return }
        idToTask.removeValue(forKey: entry.id)
        if let head = entry.head {
            head.resume(throwing: error ?? URLError(.badServerResponse))
            entry.head = nil
            return
        }
        if let error, (error as? URLError)?.code != .cancelled {
            onError?(entry.id, error.localizedDescription)
        } else if error == nil {
            onEnd?(entry.id)
        } else {
            onError?(entry.id, "cancelled")
        }
    }
}

extension PiFetchProxy: URLSessionDataDelegate {
    nonisolated func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                                completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        let id = dataTask.taskIdentifier
        MainActor.assumeIsolated { self.didReceive(response: response, taskID: id) }
        completionHandler(.allow)
    }

    nonisolated func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let id = dataTask.taskIdentifier
        MainActor.assumeIsolated { self.didReceive(data: data, taskID: id) }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let id = task.taskIdentifier
        MainActor.assumeIsolated { self.didComplete(taskID: id, error: error) }
    }
}
