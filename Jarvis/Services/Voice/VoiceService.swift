import Foundation
import Observation
import ReverbKit

/// App-side owner of the on-device Reverb TTS models and synthesis.
@MainActor
@Observable
final class VoiceService {
    enum ModelState: Equatable {
        case notInstalled
        case downloading(Double)
        case loading
        case ready
        case failed(String)
    }

    /// Speech generation models (backbone + codec decoder, ~370 MB).
    private(set) var modelState: ModelState = .notInstalled
    /// Voice-cloning codec encoder (~400 MB), fetched the first time the user clones a voice.
    private(set) var encoderState: ModelState = .notInstalled
    /// Set when the engine is loaded and generating with Reverb (otherwise the system voice is used).
    var isReverbActive: Bool { modelState == .ready }

    @ObservationIgnored let store = ReverbModelStore(root: ReverbModelStore.defaultRoot())
    /// What speech needs; the encoder is optional and downloaded on demand.
    @ObservationIgnored let speechSet = ReverbModelSet.recommended(includeEncoder: false)
    @ObservationIgnored let fullSet = ReverbModelSet.recommended(includeEncoder: true)
    @ObservationIgnored private var engine: ReverbEngine?
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var downloadTask: Task<Void, Never>?
    @ObservationIgnored private var encoderTask: Task<Void, Error>?

    static var customVoicesDirectory: URL {
        let url = URL.applicationSupportDirectory.appending(path: "Voices", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    var speechDownloadMB: Int { Int(speechSet.totalBytes / 1_000_000) }
    var encoderDownloadMB: Int { Int((fullSet.encoder?.size ?? 0) / 1_000_000) }

    func refreshState() async {
        // Earlier builds used a Core ML codec decoder that decodes to silence on some setups.
        let legacyDecoder = ReverbModelStore.defaultRoot().appending(path: "codec_decoder_coreml_fp16.pte")
        try? FileManager.default.removeItem(at: legacyDecoder)
        if let encoder = fullSet.encoder, await store.isInstalled(encoder) { encoderState = .ready }
        let installed = await store.isInstalled(speechSet)
        if !installed {
            if case .downloading = modelState { return }
            modelState = .notInstalled
        } else if modelState == .notInstalled || modelState != .ready {
            await load()
        }
    }

    func presetVoices() -> [ReverbVoice] {
        (try? store.presetVoices()) ?? []
    }

    func presetVoiceNames() -> [String] {
        (try? store.presetVoiceNames()) ?? []
    }

    func presetVoice(named name: String) -> ReverbVoice? {
        try? store.presetVoice(named: name)
    }

    // MARK: Download / load

    func download() {
        guard downloadTask == nil else { return }
        modelState = .downloading(0)
        downloadTask = Task {
            defer { downloadTask = nil }
            do {
                try await store.download(speechSet) { fraction in
                    Task { @MainActor in
                        guard case .downloading = self.modelState else { return }
                        self.modelState = .downloading(fraction)
                    }
                }
                await load()
            } catch is CancellationError {
                modelState = .notInstalled
            } catch {
                modelState = .failed(error.localizedDescription)
            }
        }
    }

    func cancelDownload() {
        downloadTask?.cancel()
        downloadTask = nil
        modelState = .notInstalled
    }

    /// Downloads the codec encoder used for cloning (no-op when present).
    func ensureEncoder() async throws {
        if encoderState == .ready { return }
        if let encoderTask { return try await encoderTask.value }
        encoderState = .downloading(0)
        let task = Task<Void, Error> {
            try await store.download(fullSet) { fraction in
                Task { @MainActor in
                    guard case .downloading = self.encoderState else { return }
                    self.encoderState = .downloading(fraction)
                }
            }
        }
        encoderTask = task
        defer { encoderTask = nil }
        do {
            try await task.value
            encoderState = .ready
        } catch {
            encoderState = .failed(error.localizedDescription)
            throw error
        }
    }

    /// Waits for an in-flight load (or loads installed Reverb models) so cold-launch playback
    /// speaks in the assistant's configured Reverb voice instead of falling back early.
    func ensureReadyIfInstalled() async {
        if modelState == .ready { return }
        if let loadTask { await loadTask.value; return }
        if await store.isInstalled(speechSet) { await load() }
    }

    func load() async {
        if let loadTask { return await loadTask.value }
        let task = Task {
            modelState = .loading
            do {
                let engine = ReverbEngine(store: store, modelSet: fullSet)
                try await engine.load()
                self.engine = engine
                modelState = .ready
                // Compile kernels in the background so the first reply starts quickly.
                Task.detached(priority: .utility) { try? await engine.warmUp() }
            } catch {
                engine = nil
                modelState = .failed(error.localizedDescription)
            }
        }
        loadTask = task
        await task.value
        loadTask = nil
    }

    func deleteModels() async {
        await engine?.unload()
        engine = nil
        for file in fullSet.files { try? await store.remove(file) }
        modelState = .notInstalled
        encoderState = .notInstalled
    }

    // MARK: Synthesis

    /// Produces 24 kHz mono audio for `text` in the given voice. Falls back to the system voice
    /// if the Reverb models aren't installed or generation fails.
    func synthesize(_ text: String, voice: ReverbVoice?, language: String) async -> [Float] {
        if let engine, let voice, modelState == .ready {
            do {
                return try await engine.synthesize(text, voice: voice, language: language)
            } catch {
                print("Reverb synthesis failed, using system voice: \(error)")
            }
        }
        return await SystemSpeech.synthesize(SpeechText.speakable(text), language: language)
    }

    /// Play a voice sample unless another recording or playback started while it was being prepared.
    func preview(_ text: String, voice: ReverbVoice?, language: String, preferReference: Bool) async {
        let hub = AudioEngineHub.shared
        hub.stopPlayback()
        let generation = hub.playbackGeneration
        let samples: [Float]
        if preferReference, let engine, let voice, modelState == .ready,
           let reference = try? await engine.referenceAudio(for: voice) {
            samples = reference
        } else {
            guard generation == hub.playbackGeneration, !Task.isCancelled else { return }
            samples = await synthesize(text, voice: voice, language: language)
        }
        guard generation == hub.playbackGeneration, !Task.isCancelled else { return }
        hub.enqueue(samples)
        await hub.waitForPlaybackToDrain()
    }

    // MARK: Cloning

    func cloneVoice(name: String, samples: [Float], sampleRate: Double, transcript: String, language: String) async throws -> ReverbVoice {
        if engine == nil || modelState != .ready {
            guard await store.isInstalled(speechSet) else { throw VoiceServiceError.modelsNotInstalled }
            await load()
        }
        guard let engine else { throw VoiceServiceError.modelsNotInstalled }
        try await ensureEncoder()
        return try await engine.cloneVoice(name: name, samples: samples, sampleRate: sampleRate,
                                           transcript: transcript, language: language)
    }
}

enum VoiceServiceError: LocalizedError {
    case modelsNotInstalled
    var errorDescription: String? {
        "Download the Reverb voice models first (Settings → On-device models). Cloning runs entirely on your device."
    }
}

extension VoiceProfile {
    var reverbVoice: ReverbVoice? { try? ReverbVoice.decode(from: voiceData) }
}
