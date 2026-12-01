import Foundation
import ReverbKit

/// Streams assistant text into speech: cuts the token stream at sentence boundaries and
/// synthesizes each chunk while the previous one plays, so audio starts after one sentence.
@MainActor
final class SpeechPipeline {
    private let voiceService: VoiceService
    private let voice: ReverbVoice?
    private let language: String
    private let hub = AudioEngineHub.shared
    private var chunker = SentenceChunker()
    private let continuation: AsyncStream<String>.Continuation
    private var worker: Task<Void, Never>?
    private(set) var isCancelled = false
    private(set) var spokeAnything = false
    /// Called once, when the first synthesized audio is handed to the player.
    var onFirstAudio: (() -> Void)?

    init(voiceService: VoiceService, voice: ReverbVoice?, language: String) {
        self.voiceService = voiceService
        self.voice = voice
        self.language = language
        let (stream, continuation) = AsyncStream<String>.makeStream()
        self.continuation = continuation
        worker = Task { [weak self] in
            for await chunk in stream {
                guard let self, !self.isCancelled else { break }
                let samples = await self.voiceService.synthesize(chunk, voice: self.voice, language: self.language)
                guard !self.isCancelled else { break }
                self.hub.enqueue(samples)
                if !self.spokeAnything, !samples.isEmpty {
                    self.spokeAnything = true
                    self.onFirstAudio?()
                    self.onFirstAudio = nil
                }
            }
        }
    }

    func feed(_ delta: String) {
        guard !isCancelled else { return }
        for chunk in chunker.append(delta) { continuation.yield(chunk) }
    }

    func finish() {
        for chunk in chunker.flush() { continuation.yield(chunk) }
        continuation.finish()
    }

    /// Waits for synthesis to finish and all audio to be played.
    func waitUntilDone() async {
        await worker?.value
        if !isCancelled { await hub.waitForPlaybackToDrain() }
    }

    func cancel() {
        isCancelled = true
        continuation.finish()
        worker?.cancel()
        hub.stopPlayback()
    }
}
