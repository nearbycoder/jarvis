@preconcurrency import AVFoundation
import Foundation

/// Fallback synthesizer (Apple's on-device voices) used until the Reverb models are installed.
/// Renders into buffers so playback goes through the same engine (echo cancellation, metering).
@MainActor
enum SystemSpeech {
    private static var voiceCache: [String: AVSpeechSynthesisVoice?] = [:]

    static func synthesize(_ text: String, language: String) async -> [Float] {
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = bestVoice(for: language)
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate * 1.05
        let synthesizer = AVSpeechSynthesizer()
        let collector = SampleCollector()
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let once = OnceFlag()
            synthesizer.write(utterance) { buffer in
                guard let pcm = buffer as? AVAudioPCMBuffer else { return }
                if pcm.frameLength == 0 {
                    if once.fire() { cont.resume() }
                    return
                }
                collector.append(AudioUtils.monoSamples(from: pcm), sampleRate: pcm.format.sampleRate)
            }
        }
        _ = synthesizer
        let (raw, rate) = collector.take()
        guard !raw.isEmpty, rate > 0 else { return [] }
        return AudioUtils.resample(raw, from: rate, to: 24_000)
    }

    static func bestVoice(for language: String) -> AVSpeechSynthesisVoice? {
        if let cached = voiceCache[language] { return cached }
        let voices = AVSpeechSynthesisVoice.speechVoices().filter { $0.language.hasPrefix(language) }
        let preferredRegion = ["en": "en-US", "pt": "pt-BR", "es": "es-ES", "fr": "fr-FR", "de": "de-DE", "it": "it-IT", "pl": "pl-PL"][language]
        let ranked = voices.sorted { a, b in
            if a.quality != b.quality { return a.quality.rawValue > b.quality.rawValue }
            return (a.language == preferredRegion) && (b.language != preferredRegion)
        }
        let resolved = ranked.first ?? AVSpeechSynthesisVoice(language: preferredRegion ?? language)
        voiceCache[language] = .some(resolved)
        return resolved
    }
}

final class SampleCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [Float] = []
    private var rate: Double = 0
    func append(_ s: [Float], sampleRate: Double) {
        lock.withLock {
            if rate == 0 { rate = sampleRate }
            if sampleRate == rate {
                storage.append(contentsOf: s)
            } else {
                storage.append(contentsOf: AudioUtils.resample(s, from: sampleRate, to: rate))
            }
        }
    }
    func take() -> ([Float], Double) { lock.withLock { (storage, rate) } }
}
