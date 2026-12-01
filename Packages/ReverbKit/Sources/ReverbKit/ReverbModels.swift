import Foundation

/// Which ExecuTorch delegate runs the backbone.
///
/// Only XNNPACK is available: Reverb's MLX programs (v1.0.0) target Software Mansion's
/// ExecuTorch 1.4.1 fork and do not execute on upstream ExecuTorch 1.5/1.6. When a
/// compatible MLX export is published, add a case here and link `backend_mlx`.
public enum ReverbBackend: String, Codable, Sendable, CaseIterable {
    /// CPU via XNNPACK (int8 dynamic activations, int8 weights). Works on device, simulator and Mac.
    case xnnpack
}

/// One downloadable model file.
public struct ReverbModelFile: Sendable, Hashable, Codable {
    public let fileName: String
    public let url: URL
    /// Exact size in bytes, used to verify downloads.
    public let size: Int64

    public init(fileName: String, url: URL, size: Int64) {
        self.fileName = fileName
        self.url = url
        self.size = size
    }

    static let reverbRepo = "https://huggingface.co/software-mansion/Reverb-TTS/resolve/v1.0.0/"
    static let codecRepo = "https://huggingface.co/software-mansion/higgs-audio-v2-tokenizer-Reverb/resolve/v1.0.0/"

    public static let xnnpackBackbone = ReverbModelFile(
        fileName: "reverb_xnnpack_8da8w.pte", url: URL(string: reverbRepo + "model/executorch/xnnpack/int8a8/reverb_xnnpack_8da8w.pte")!, size: 325_742_336)
    /// XNNPACK (CPU) codec decoder. The Core ML decoder export decodes to all-zero audio in the
    /// iOS Simulator (Core ML CPU path), so the portable XNNPACK program is used everywhere.
    public static let codecDecoder = ReverbModelFile(
        fileName: "codec_decoder_xnnpack_fp16.pte", url: URL(string: codecRepo + "decoder/xnnpack/fp16/codec_decoder_xnnpack_fp16.pte")!, size: 83_713_796)
    /// XNNPACK (CPU) codec encoder. The Core ML encoder exports return all-zero codes on
    /// upstream ExecuTorch 1.6 (and crash on CPU from 185 frames), so they are not used.
    public static let codecEncoder = ReverbModelFile(
        fileName: "codec_encoder_xnnpack_int8.pte", url: URL(string: codecRepo + "encoder/xnnpack/int8/codec_encoder_xnnpack_int8.pte")!, size: 399_621_120)
}

/// The programs a configuration needs: backbone, codec decoder, and (for cloning) the codec encoder.
public struct ReverbModelSet: Sendable, Hashable, Codable {
    public var backend: ReverbBackend
    public var backbone: ReverbModelFile
    public var decoder: ReverbModelFile
    /// Needed only to clone voices from recordings.
    public var encoder: ReverbModelFile?

    public init(backend: ReverbBackend, includeEncoder: Bool = true) {
        self.backend = backend
        switch backend {
        case .xnnpack: backbone = .xnnpackBackbone
        }
        decoder = .codecDecoder
        encoder = includeEncoder ? .codecEncoder : nil
    }

    public var files: [ReverbModelFile] { [backbone, decoder] + (encoder.map { [$0] } ?? []) }
    public var totalBytes: Int64 { files.reduce(0) { $0 + $1.size } }

    /// XNNPACK backbone + Core ML codec: the combination verified to run on upstream
    /// ExecuTorch 1.6 on device, simulator and macOS.
    public static func recommended(includeEncoder: Bool = true) -> ReverbModelSet {
        ReverbModelSet(backend: .xnnpack, includeEncoder: includeEncoder)
    }
}

/// Downloads, verifies and locates Reverb model files under a root directory.
public actor ReverbModelStore {
    public let root: URL
    private var activeDownloads: [String: Task<Void, any Error>] = [:]

    public init(root: URL) {
        self.root = root
    }

    /// `Application Support/ReverbKit/models`, excluded from iCloud backup.
    public static func defaultRoot() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("ReverbKit/models", isDirectory: true)
    }

    public func url(for file: ReverbModelFile) -> URL {
        root.appendingPathComponent(file.fileName)
    }

    public func isInstalled(_ file: ReverbModelFile) -> Bool {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url(for: file).path)
        return (attributes?[.size] as? NSNumber)?.int64Value == file.size
    }

    public func isInstalled(_ set: ReverbModelSet) -> Bool {
        set.files.allSatisfy { isInstalled($0) }
    }

    public func missingFiles(_ set: ReverbModelSet) -> [ReverbModelFile] {
        set.files.filter { !isInstalled($0) }
    }

    /// Bytes still to download for `set`.
    public func remainingBytes(_ set: ReverbModelSet) -> Int64 {
        missingFiles(set).reduce(0) { $0 + $1.size }
    }

    /// Downloads every missing file of `set`. `progress` gets the overall fraction (0…1).
    /// Interrupted downloads resume where they stopped.
    public func download(_ set: ReverbModelSet, progress: @Sendable @escaping (Double) -> Void) async throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var excluded = root
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? excluded.setResourceValues(values)

        let total = Double(set.totalBytes)
        let missing = missingFiles(set)
        var done = Double(set.totalBytes - missing.reduce(0) { $0 + $1.size })
        progress(done / total)
        for file in missing {
            try Task.checkCancellation()
            let base = done
            try await download(file) { written in progress(min(1, (base + Double(written)) / total)) }
            done += Double(file.size)
            progress(done / total)
        }
    }

    /// Deletes a file (e.g. the backbone of a backend that is no longer used).
    public func remove(_ file: ReverbModelFile) throws {
        let target = url(for: file)
        if FileManager.default.fileExists(atPath: target.path) { try FileManager.default.removeItem(at: target) }
        try? FileManager.default.removeItem(at: partialURL(for: file))
    }

    /// Bundled preset voices (16, in 7 languages).
    public nonisolated func presetVoices() throws -> [ReverbVoice] {
        try ReverbResources.presetVoices()
    }

    /// Names of bundled preset voices without decoding their JSON payloads.
    public nonisolated func presetVoiceNames() throws -> [String] {
        try ReverbResources.presetVoiceNames()
    }

    /// Decodes a single bundled preset voice by name.
    public nonisolated func presetVoice(named name: String) throws -> ReverbVoice? {
        try ReverbResources.presetVoice(named: name)
    }

    // MARK: - Single file

    private func partialURL(for file: ReverbModelFile) -> URL {
        root.appendingPathComponent(file.fileName + ".partial")
    }

    private func download(_ file: ReverbModelFile, progress: @Sendable @escaping (Int64) -> Void) async throws {
        if let running = activeDownloads[file.fileName] {
            return try await running.value
        }
        let destination = url(for: file)
        let partial = partialURL(for: file)
        let task = Task {
            try await RangedDownloader.fetch(file.url, to: partial, expectedSize: file.size, progress: progress)
            let size = (try FileManager.default.attributesOfItem(atPath: partial.path)[.size] as? NSNumber)?.int64Value
            guard size == file.size else {
                try? FileManager.default.removeItem(at: partial)
                throw ReverbError.download("\(file.fileName) has \(size ?? 0) bytes, expected \(file.size).")
            }
            if FileManager.default.fileExists(atPath: destination.path) { try FileManager.default.removeItem(at: destination) }
            try FileManager.default.moveItem(at: partial, to: destination)
        }
        activeDownloads[file.fileName] = task
        defer { activeDownloads[file.fileName] = nil }
        try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }
}

/// Streams a URL into a file with HTTP Range resume, reporting bytes on disk.
enum RangedDownloader {
    static func fetch(_ url: URL, to destination: URL, expectedSize: Int64, progress: @Sendable @escaping (Int64) -> Void) async throws {
        let fm = FileManager.default
        if !fm.fileExists(atPath: destination.path) { fm.createFile(atPath: destination.path, contents: nil) }
        var offset = (try fm.attributesOfItem(atPath: destination.path)[.size] as? NSNumber)?.int64Value ?? 0
        if offset > expectedSize { try Data().write(to: destination); offset = 0 }
        if offset == expectedSize { progress(offset); return }

        var request = URLRequest(url: url)
        request.timeoutInterval = 60
        if offset > 0 { request.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range") }

        let delegate = DownloadDelegate(destination: destination, offset: offset, progress: progress)
        let session = URLSession(configuration: .default, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                delegate.continuation = continuation
                let task = session.dataTask(with: request)
                delegate.task = task
                task.resume()
            }
        } onCancel: {
            delegate.cancel()
        }
    }

    private final class DownloadDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let lock = NSRecursiveLock()
        private let destination: URL
        private var handle: FileHandle?
        private var written: Int64
        private let progress: @Sendable (Int64) -> Void
        private var lastReport = Date.distantPast
        var continuation: CheckedContinuation<Void, any Error>?
        var task: URLSessionDataTask?

        init(destination: URL, offset: Int64, progress: @Sendable @escaping (Int64) -> Void) {
            self.destination = destination
            self.written = offset
            self.progress = progress
        }

        func cancel() {
            lock.lock(); let task = task; lock.unlock()
            task?.cancel()
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            lock.lock(); defer { lock.unlock() }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            do {
                let handle = try FileHandle(forWritingTo: destination)
                if status == 206 {
                    try handle.seekToEnd()
                } else if status == 200 {
                    try handle.truncate(atOffset: 0)  // server ignored Range: start over
                    written = 0
                } else {
                    completionHandler(.cancel)
                    finish(ReverbError.download("HTTP \(status) for \(response.url?.lastPathComponent ?? "file")"))
                    return
                }
                self.handle = handle
                completionHandler(.allow)
            } catch {
                completionHandler(.cancel)
                finish(error)
            }
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            lock.lock()
            do { try handle?.write(contentsOf: data) } catch {
                lock.unlock()
                dataTask.cancel()
                finish(error)
                return
            }
            written += Int64(data.count)
            let now = Date()
            let report = now.timeIntervalSince(lastReport) > 0.1
            if report { lastReport = now }
            let value = written
            lock.unlock()
            if report { progress(value) }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
            lock.lock(); let value = written; lock.unlock()
            progress(value)
            if let error = error as? URLError, error.code == .cancelled {
                finish(CancellationError())
            } else {
                finish(error)
            }
        }

        private func finish(_ error: (any Error)?) {
            lock.lock()
            try? handle?.close()
            handle = nil
            let continuation = self.continuation
            self.continuation = nil
            lock.unlock()
            if let error { continuation?.resume(throwing: error) } else { continuation?.resume() }
        }
    }
}

/// Files bundled with the package.
public enum ReverbResources {
    public static var tokenizerURL: URL? { Bundle.module.url(forResource: "tokenizer", withExtension: "json") }

    public static func presetVoiceNames() throws -> [String] {
        guard let dir = Bundle.module.url(forResource: "voices", withExtension: nil) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
            .map { $0.deletingPathExtension().lastPathComponent }
            .sorted()
    }

    public static func presetVoices() throws -> [ReverbVoice] {
        guard let dir = Bundle.module.url(forResource: "voices", withExtension: nil) else { return [] }
        let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        return try files.map { try ReverbVoice.decode(from: Data(contentsOf: $0)) }
    }

    public static func presetVoice(named name: String) throws -> ReverbVoice? {
        guard let url = Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "voices") else { return nil }
        return try ReverbVoice.decode(from: Data(contentsOf: url))
    }
}
