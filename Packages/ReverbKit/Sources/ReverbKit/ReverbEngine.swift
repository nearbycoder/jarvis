import Dispatch
import Foundation

/// Per-call synthesis settings. Defaults match the on-device tuning of React Native ExecuTorch.
public struct ReverbOptions: Sendable, Hashable {
    public enum Pace: String, Sendable, Hashable, Codable {
        /// Follow the reference's speaking time (silent edges dropped, long pauses capped).
        case speech
        /// Follow the whole recording, pauses included.
        case recording
    }

    /// Main diffusion passes (polish adds two more inside the program). 6 on device; 8 is the Python default.
    public var steps: Int = 6
    /// Held codes re-masked per new commit, 0…1.
    public var remaskRatio: Double = 0.25
    /// Seed for reproducible takes; random when nil. Chunk `i` uses `seed + i`.
    public var seed: UInt32?
    /// Speaking rate factor, 0.5…2.
    public var speed: Double = 1.0
    public var pace: Pace = .speech
    /// Maximum seconds of speech per chunk (≤ 40.96). Smaller chunks start playing sooner.
    public var maxChunkDuration: Double = 20
    /// Cut 0.2 s off each chunk's end, trim silent edges, then append a punctuation pause.
    public var postprocess: Bool = true
    public var endCut: Double = 0.2
    public var silenceThreshold: Float = -50
    public var keepSilence: Double = 0.1

    public init(steps: Int = 6, remaskRatio: Double = 0.25, seed: UInt32? = nil, speed: Double = 1.0,
                pace: Pace = .speech, maxChunkDuration: Double = 20, postprocess: Bool = true) {
        self.steps = steps
        self.remaskRatio = remaskRatio
        self.seed = seed
        self.speed = speed
        self.pace = pace
        self.maxChunkDuration = maxChunkDuration
        self.postprocess = postprocess
    }
}

/// On-device Reverb-TTS: text → 24 kHz speech in the voice of a short reference clip.
///
/// All inference runs on the engine's own serial queue, never on the caller's thread or
/// the cooperative pool.
public actor ReverbEngine {
    public static let sampleRate: Double = Reverb.sampleRate

    public let store: ReverbModelStore
    public let modelSet: ReverbModelSet
    private let normalizer: any ReverbTextNormalizing
    private let queue = DispatchSerialQueue(label: "ReverbEngine", qos: .userInitiated)

    public nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    private var tokenizer: ReverbTokenizer?
    private var backbone: ReverbBackboneProgram?
    private var decoder: ReverbCodecDecoder?
    private var encoder: ReverbCodecEncoder?

    public init(store: ReverbModelStore, modelSet: ReverbModelSet, normalizer: any ReverbTextNormalizing = ReverbTextNormalizer()) {
        self.store = store
        self.modelSet = modelSet
        self.normalizer = normalizer
    }

    public var isLoaded: Bool { backbone != nil && decoder != nil && tokenizer != nil }

    /// Loads the tokenizer, backbone and codec decoder. The encoder loads on the first `cloneVoice`.
    public func load() async throws {
        if isLoaded { return }
        let required = [modelSet.backbone, modelSet.decoder]
        var missing: [String] = []
        for file in required where !(await store.isInstalled(file)) { missing.append(file.fileName) }
        guard missing.isEmpty else { throw ReverbError.modelsMissing(missing) }
        let backboneURL = await store.url(for: modelSet.backbone)
        let decoderURL = await store.url(for: modelSet.decoder)

        guard let tokenizerURL = ReverbResources.tokenizerURL else { throw ReverbError.runtime("tokenizer.json is missing from the bundle") }
        tokenizer = try ReverbTokenizer(url: tokenizerURL)
        backbone = try ReverbBackboneProgram(url: backboneURL)
        decoder = try ReverbCodecDecoder(url: decoderURL)
    }

    /// Runs one short synthesis so the first real request doesn't pay for kernel compilation.
    public func warmUp() async throws {
        try await load()
        guard let voice = try ReverbResources.presetVoice(named: "en_male_narrator_1") else { return }
        var options = ReverbOptions(steps: 1, seed: 0, postprocess: false)
        options.maxChunkDuration = 5
        _ = try synthesizeAll("Hi.", voice: voice, language: "en", options: options)
    }

    public func unload() {
        backbone = nil
        decoder = nil
        encoder = nil
        tokenizer = nil
    }

    // MARK: - Synthesis

    /// Synthesizes the whole text and returns 24 kHz mono samples.
    public func synthesize(_ text: String, voice: ReverbVoice, language: String, options: ReverbOptions = .init()) async throws -> [Float] {
        try await load()
        return try synthesizeAll(text, voice: voice, language: language, options: options)
    }

    /// Streams audio one text chunk (a sentence group of at most `maxChunkDuration`) at a time.
    /// Cancelling the consuming task stops synthesis between diffusion passes.
    public nonisolated func stream(_ text: String, voice: ReverbVoice, language: String, options: ReverbOptions = .init()) -> AsyncThrowingStream<[Float], any Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    try await self.load()
                    try await self.runStreaming(text, voice: voice, language: language, options: options, into: continuation)
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error is CancellationError ? ReverbError.cancelled : error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// The text chunks `text` would be synthesized in (for UI/progress).
    public func chunks(of text: String, voice: ReverbVoice, language: String, options: ReverbOptions = .init()) async throws -> [String] {
        try await load()
        return try plan(text, voice: voice, language: language, options: options).chunks
    }

    private func runStreaming(_ text: String, voice: ReverbVoice, language: String, options: ReverbOptions,
                              into continuation: AsyncThrowingStream<[Float], any Error>.Continuation) throws {
        try run(text, voice: voice, language: language, options: options) { chunk, _, _ in continuation.yield(chunk) }
    }

    private func synthesizeAll(_ text: String, voice: ReverbVoice, language: String, options: ReverbOptions) throws -> [Float] {
        var audio: [Float] = []
        try run(text, voice: voice, language: language, options: options) { chunk, _, _ in
            if audio.isEmpty { audio = chunk } else { audio.append(contentsOf: chunk) }
        }
        return audio
    }

    private struct Plan {
        var chunks: [String]
        var encode: (String) -> [Int32]
        var targetFrames: (String) -> Int
    }

    private func plan(_ text: String, voice: ReverbVoice, language: String, options: ReverbOptions) throws -> Plan {
        guard let tokenizer, let backbone, let decoder else { throw ReverbError.notLoaded }
        guard Reverb.languages.contains(language) else { throw ReverbError.unsupportedLanguage(language) }
        try voice.validate()
        guard (0.5...2).contains(options.speed) else { throw ReverbError.invalidArgument("speed must be between 0.5 and 2.") }
        guard options.steps > 0 else { throw ReverbError.invalidArgument("steps must be positive.") }
        guard (0...1).contains(options.remaskRatio) else { throw ReverbError.invalidArgument("remaskRatio must be in [0, 1].") }

        let minFrames = max(10, backbone.targetFrames.lowerBound, decoder.frames.lowerBound)
        let maxFrames = min(backbone.targetFrames.upperBound, decoder.frames.upperBound)
        let maxDuration = Double(maxFrames) / Double(Reverb.frameRate)
        guard options.maxChunkDuration > 0, options.maxChunkDuration <= maxDuration else {
            throw ReverbError.invalidArgument("maxChunkDuration must be above 0 and at most \(maxDuration) s.")
        }

        let references = voice.referenceFrames
        let paceFrames = options.pace == .speech ? min(voice.speechFrames ?? references, references) : references
        let transcript = voice.transcript
        let refWeight = ReverbText.spokenWeight(transcript)
        let promptLimit = backbone.promptTokens.upperBound
        // Cache chunk encodings within this plan so `partition` and `run` don't tokenize the same chunk twice.
        var encodedCache: [String: [Int32]] = [:]
        let encode: (String) -> [Int32] = { piece in
            if let hit = encodedCache[piece] { return hit }
            let ids = tokenizer.encode(ReverbText.prompt(language: language, transcript: transcript, text: piece))
            encodedCache[piece] = ids
            return ids
        }
        guard encode("").count < promptLimit else {
            throw ReverbError.invalidVoice("The voice's transcript leaves no room for text in the \(promptLimit)-token prompt.")
        }
        let estimate: (String) -> Double = {
            Double(ReverbText.estimateTargetFrames(text: $0, referenceWeight: refWeight, referenceFrames: paceFrames)) / options.speed
        }
        let prepared = ReverbText.prepare(text, language: language, normalizer: normalizer)
        guard !prepared.isEmpty else { return Plan(chunks: [], encode: encode, targetFrames: { _ in minFrames }) }
        let chunks = ReverbText.partition(prepared, maxDuration: options.maxChunkDuration,
                                          duration: { estimate($0) / Double(Reverb.frameRate) },
                                          fits: { encode($0).count <= promptLimit })
        return Plan(chunks: chunks, encode: encode, targetFrames: {
            min(max(ReverbText.roundHalfEven(estimate($0)), minFrames), maxFrames)
        })
    }

    private func run(_ text: String, voice: ReverbVoice, language: String, options: ReverbOptions,
                     yield: (_ audio: [Float], _ index: Int, _ total: Int) -> Void) throws {
        let plan = try plan(text, voice: voice, language: language, options: options)
        let reference = voice.codes.map(Int64.init)
        let seed = options.seed ?? UInt32.random(in: .min ... .max)
        for (index, chunk) in plan.chunks.enumerated() {
            try Task.checkCancellation()
            let ids = plan.encode(chunk)
            guard ids.count <= (backbone?.promptTokens.upperBound ?? 512) else {
                throw ReverbError.invalidArgument("\"\(chunk)\" does not fit the prompt.")
            }
            let audio = try synthesizeChunk(ids: ids, reference: reference, frames: plan.targetFrames(chunk),
                                            seed: seed &+ UInt32(truncatingIfNeeded: index), options: options,
                                            pause: ReverbText.pauseAfter(chunk))
            yield(audio, index, plan.chunks.count)
        }
    }

    private func synthesizeChunk(ids: [Int32], reference: [Int64], frames: Int, seed: UInt32, options: ReverbOptions, pause: Double) throws -> [Float] {
        guard let backbone, let decoder else { throw ReverbError.notLoaded }
        let slots = 2 * frames
        var tokens = [Int64](repeating: Reverb.maskCode, count: Reverb.codebooks * frames)
        let schedule = ReverbSampler.commitSchedule(steps: options.steps)
        var random = Mulberry32(seed: seed)

        // 1. Prefill the prompt and the reference.
        let session = try backbone.open(ids: ids, reference: reference, frames: frames)

        // 2. Main passes over codebooks 0-1.
        for step in 0..<options.steps {
            try Task.checkCancellation()
            let pass = try session.step(tokens)
            guard pass.confidence.count >= slots, pass.prediction.count >= slots, pass.held.count >= slots else {
                throw ReverbError.runtime("step returned \(pass.confidence.count) slots, expected \(slots)")
            }
            ReverbSampler.samplePass(tokens: &tokens, frames: frames, confidence: pass.confidence, prediction: pass.prediction,
                                     held: pass.held, step: step, schedule: schedule, remaskRatio: options.remaskRatio, random: &random)
        }

        // 3. Polish codebooks 2-7.
        try Task.checkCancellation()
        let fine = try session.polish(tokens)
        guard fine.count == (Reverb.codebooks - 2) * frames else { throw ReverbError.runtime("polish returned \(fine.count) codes") }
        tokens.replaceSubrange(slots..<tokens.count, with: fine)

        // 4. Decode.
        var audio = try decoder.decode(tokens, frames: frames)

        // 5. Cut the end, trim silent edges.
        if options.postprocess {
            let end = max(0, audio.count - Int(options.endCut * Reverb.sampleRate))
            audio = ReverbAudio.trimSilence(audio[..<end], threshold: options.silenceThreshold, keep: options.keepSilence)
        }
        ReverbAudio.clampInPlace(&audio)

        // 6. The pause the final punctuation calls for.
        let pauseSamples = Int((pause * Reverb.sampleRate).rounded())
        if pauseSamples > 0 { audio.append(contentsOf: repeatElement(Float(0), count: pauseSamples)) }
        return audio
    }

    /// Decodes a voice's reference codes back to audio (24 kHz), e.g. to preview a voice.
    public func referenceAudio(for voice: ReverbVoice) async throws -> [Float] {
        try await load()
        guard let decoder else { throw ReverbError.notLoaded }
        try voice.validate()
        let frames = voice.referenceFrames
        guard decoder.frames.contains(frames) else { throw ReverbError.invalidVoice("\(frames) frames cannot be decoded") }
        return try decoder.decode(voice.codes.map(Int64.init), frames: frames).map { max(-1, min(1, $0)) }
    }

    /// Diagnostic: per-codebook agreement between one-shot and windowed encoding of `audio`.
    public func debugEncodeAgreement(_ audio: [Float], window: Int, overlap: Int) async throws -> [Double] {
        let encoder = try await loadEncoder()
        let full = try encoder.encodeForTesting(audio, window: Int.max / 2, overlap: 0)
        let windowed = try encoder.encodeForTesting(audio, window: window, overlap: overlap)
        let frames = full.count / Reverb.codebooks
        return (0..<Reverb.codebooks).map { cb in
            Double((0..<frames).filter { full[cb * frames + $0] == windowed[cb * frames + $0] }.count) / Double(frames)
        }
    }

    private func loadEncoder() async throws -> ReverbCodecEncoder {
        if let encoder { return encoder }
        guard let file = modelSet.encoder else { throw ReverbError.invalidArgument("This model set has no codec encoder; voice cloning is unavailable.") }
        guard await store.isInstalled(file) else { throw ReverbError.modelsMissing([file.fileName]) }
        let loaded = try ReverbCodecEncoder(url: await store.url(for: file))
        encoder = loaded
        return loaded
    }

    // MARK: - Voice cloning

    /// Encodes a recording (1–20 s; 3–10 s of clean single-speaker speech works best) into a voice.
    /// - Parameters:
    ///   - samples: Mono samples at `sampleRate` (any rate; resampled to 24 kHz).
    ///   - transcript: Exactly what the recording says (it is normalized here).
    public func cloneVoice(name: String, samples: [Float], sampleRate: Double, transcript: String, language: String) async throws -> ReverbVoice {
        guard Reverb.languages.contains(language) else { throw ReverbError.unsupportedLanguage(language) }
        let spoken = ReverbText.prepare(transcript, language: language, normalizer: normalizer)
        guard !spoken.isEmpty else { throw ReverbError.invalidArgument("The transcript cannot be empty.") }
        let encoder = try await loadEncoder()

        var audio = try ReverbAudio.resample(samples, from: sampleRate, to: Reverb.sampleRate)
        audio = ReverbAudio.raiseQuiet(audio)
        let count = audio.count / Reverb.frameSamples
        let range = max(encoder.frames.lowerBound, 2)...min(encoder.frames.upperBound, 512)
        guard range.contains(count) else {
            throw ReverbError.invalidArgument(String(format: "The recording must last %.0f to %.0f seconds (got %.1f s).",
                                                     Double(range.lowerBound) / 25, Double(range.upperBound) / 25,
                                                     Double(audio.count) / Reverb.sampleRate))
        }
        let clip = Array(audio.prefix(count * Reverb.frameSamples))
        try Task.checkCancellation()
        let codes = try encoder.encode(clip)
        guard codes.count == Reverb.codebooks * count else { throw ReverbError.runtime("encoder returned \(codes.count) codes") }
        let speechFrames = ReverbText.roundHalfEven(ReverbAudio.speechLength(clip) * Double(Reverb.frameRate))
        return ReverbVoice(name: name, language: language, transcript: spoken, frames: count,
                           duration: Double(count) / Double(Reverb.frameRate), speechFrames: max(1, speechFrames),
                           codes: codes.map { Int(max(0, min(Int64(Reverb.codes - 1), $0))) })
    }

    /// Clones a voice from an audio file (wav, m4a, mp3, aiff, caf…).
    public func cloneVoice(name: String, fileURL: URL, transcript: String, language: String) async throws -> ReverbVoice {
        let (samples, rate) = try ReverbAudio.loadMono(url: fileURL)
        return try await cloneVoice(name: name, samples: samples, sampleRate: rate, transcript: transcript, language: language)
    }
}
