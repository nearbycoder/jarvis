import Foundation
import Observation
@preconcurrency import WhisperKit

/// Owns the WhisperKit pipeline. All model access is serialized through this actor.
actor WhisperEngine {
    private var kit: WhisperKit?
    private(set) var loadedVariant: String?

    static var downloadBase: URL {
        let base = URL.applicationSupportDirectory.appending(path: "Models/Whisper", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }

    static func installedFolder(for variant: String) -> URL? {
        let folder = downloadBase.appending(path: "models/argmaxinc/whisperkit-coreml/\(variant)", directoryHint: .isDirectory)
        let encoder = folder.appending(path: "AudioEncoder.mlmodelc")
        return FileManager.default.fileExists(atPath: encoder.path) ? folder : nil
    }

    func load(variant: String, progress: @escaping @Sendable (Double) -> Void) async throws {
        if loadedVariant == variant, kit != nil { return }
        kit = nil
        loadedVariant = nil
        let folder: URL
        if let existing = Self.installedFolder(for: variant) {
            folder = existing
        } else {
            folder = try await WhisperKit.download(variant: variant, downloadBase: Self.downloadBase) { p in
                progress(p.fractionCompleted * 0.9)
            }
        }
        progress(0.92)
        let config = WhisperKitConfig(model: variant, downloadBase: Self.downloadBase, modelFolder: folder.path,
                                      verbose: false, logLevel: .error, prewarm: true, load: true, download: false)
        let kit = try await WhisperKit(config)
        self.kit = kit
        loadedVariant = variant
        progress(1)
    }

    func unload() {
        kit = nil
        loadedVariant = nil
    }

    /// Transcribes 16 kHz mono samples.
    func transcribe(_ samples: [Float], language: String?) async throws -> String {
        guard let kit else { throw SpeechError.modelNotLoaded }
        guard samples.count > Int(16_000 * 0.3) else { return "" }
        let options = DecodingOptions(
            task: .transcribe,
            language: language,
            temperature: 0,
            usePrefillPrompt: language != nil,
            detectLanguage: language == nil,
            skipSpecialTokens: true,
            withoutTimestamps: true,
            chunkingStrategy: samples.count > 16_000 * 30 ? .vad : nil
        )
        let results = try await kit.transcribe(audioArray: samples, decodeOptions: options)
        return Self.clean(results.map(\.text).joined(separator: " "))
    }

    func transcribe(fileURL: URL, language: String?) async throws -> String {
        let samples = try AudioProcessor.loadAudioAsFloatArray(fromPath: fileURL.path)
        return try await transcribe(samples, language: language)
    }

    /// Removes Whisper's hallucination markers for silence.
    static func clean(_ text: String) -> String {
        var t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        for marker in ["[BLANK_AUDIO]", "[ Silence ]", "(silence)", "[MUSIC]", "[Music]", "(music)"] {
            t = t.replacingOccurrences(of: marker, with: "")
        }
        t = t.trimmingCharacters(in: .whitespacesAndNewlines)
        let junk = ["Thank you.", "Thanks for watching!", "you", "."]
        return junk.contains(t) ? "" : t
    }
}

enum SpeechError: LocalizedError {
    case modelNotLoaded
    case microphoneDenied
    case nothingHeard

    var errorDescription: String? {
        switch self {
        case .modelNotLoaded: "The speech recognition model isn't ready yet."
        case .microphoneDenied: "Microphone access is off. Enable it in Settings → Privacy → Microphone."
        case .nothingHeard: "I didn't catch that."
        }
    }
}

/// UI-facing state for speech recognition.
@MainActor
@Observable
final class SpeechRecognitionService {
    enum ModelState: Equatable {
        case notInstalled
        case downloading(Double)
        case loading
        case ready
        case failed(String)
    }

    private(set) var modelState: ModelState = .notInstalled
    var selectedVariant: String {
        didSet {
            UserDefaults.standard.set(selectedVariant, forKey: "whisperVariant")
            if oldValue != selectedVariant { Task { await prepare() } }
        }
    }
    /// nil = auto-detect
    var language: String? {
        didSet { UserDefaults.standard.set(language ?? "auto", forKey: "whisperLanguage") }
    }

    @ObservationIgnored let engine = WhisperEngine()
    @ObservationIgnored private var prepareTask: Task<Void, Never>?
    @ObservationIgnored private var preparingVariant: String?

    init() {
        selectedVariant = UserDefaults.standard.string(forKey: "whisperVariant") ?? WhisperModelOption.deviceDefault.id
        let lang = UserDefaults.standard.string(forKey: "whisperLanguage") ?? "auto"
        language = lang == "auto" ? nil : lang
        modelState = WhisperEngine.installedFolder(for: selectedVariant) != nil ? .loading : .notInstalled
    }

    var isReady: Bool { modelState == .ready }

    func isInstalled(_ variant: String) -> Bool { WhisperEngine.installedFolder(for: variant) != nil }

    /// Loads (downloading first if needed) the selected model.
    func prepare() async {
        let variant = selectedVariant
        // Join an in-flight load of the same model instead of cancelling it (callers that awaited
        // the first prepare would otherwise return before the model is ready).
        if let prepareTask, preparingVariant == variant {
            await prepareTask.value
            return
        }
        prepareTask?.cancel()
        preparingVariant = variant
        let task = Task {
            modelState = isInstalled(variant) ? .loading : .downloading(0)
            do {
                try await engine.load(variant: variant) { fraction in
                    Task { @MainActor in
                        guard case .downloading = self.modelState else { return }
                        self.modelState = fraction >= 0.9 ? .loading : .downloading(fraction / 0.9)
                    }
                }
                guard !Task.isCancelled, variant == selectedVariant else { return }
                modelState = .ready
            } catch {
                guard !Task.isCancelled else { return }
                modelState = .failed(error.localizedDescription)
            }
        }
        prepareTask = task
        await task.value
        // Clear only if a newer prepare (different variant) hasn't replaced this one.
        if preparingVariant == variant {
            prepareTask = nil
            preparingVariant = nil
        }
    }

    /// Loads only if already downloaded (no surprise downloads at launch).
    func loadIfInstalled() async {
        if isInstalled(selectedVariant), modelState != .ready { await prepare() }
    }

    func transcribe(_ samples: [Float]) async throws -> String {
        if modelState != .ready { await prepare() }
        return try await engine.transcribe(samples, language: language)
    }

    func transcribe(fileURL: URL, language: String?) async throws -> String {
        if modelState != .ready { await prepare() }
        return try await engine.transcribe(fileURL: fileURL, language: language)
    }

    func deleteModel(_ variant: String) async {
        if variant == selectedVariant { await engine.unload(); modelState = .notInstalled }
        if let folder = WhisperEngine.installedFolder(for: variant) {
            try? FileManager.default.removeItem(at: folder)
        }
    }
}
