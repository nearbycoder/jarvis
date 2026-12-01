import Foundation

/// Decides whether something the microphone heard is a real request worth sending.
///
/// Rejects the usual voice-assistant false starts: silence and noise that Whisper "hallucinates"
/// into stock phrases, low-confidence mumbles, coughs and clicks, and the assistant's own voice
/// leaking back into the microphone (echo).
enum UtteranceFilter {
    struct Heard: Sendable, Equatable {
        var text: String
        /// Seconds of voiced audio the VAD detected in the capture.
        var voicedSeconds: Double
        /// Mean token log-probability over kept segments (Whisper `avgLogprob`); nil if unknown.
        var avgLogprob: Float?
        /// Highest no-speech probability among kept segments; nil if unknown.
        var noSpeechProb: Float?
    }

    enum Verdict: Equatable {
        case accept(String)
        case reject(Reason)
    }

    enum Reason: String, Equatable {
        case empty, tooShort, hallucination, lowConfidence, echo
    }

    /// Phrases Whisper produces from silence, music or noise (normalized: lowercase, no punctuation).
    static let hallucinations: Set<String> = [
        "thank you", "thanks", "thank you very much", "thank you so much", "thanks for watching",
        "thank you for watching", "thanks for watching and see you next time", "please subscribe",
        "like and subscribe", "subscribe", "you", "bye", "bye bye", "goodbye", "see you next time",
        "subtitles by the amara org community", "subtitles by", "transcription by castingwords",
        "music", "applause", "laughter", "silence", "the end", "so", "hmm", "mm", "uh", "um", "ah", "oh",
        "i", "i'm", "okay so", "and", "the", "a",
    ]

    static func evaluate(_ heard: Heard, lastAssistantReply: String?) -> Verdict {
        let text = heard.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = normalize(text)
        guard !normalized.isEmpty else { return .reject(.empty) }

        // Coughs, clicks and bumps: almost no voiced audio.
        if heard.voicedSeconds < 0.3 { return .reject(.tooShort) }

        // Stock phrases from noise — accepted only when clearly spoken and confidently recognized.
        if hallucinations.contains(normalized) {
            let confident = (heard.avgLogprob ?? -1) > -0.45 && heard.voicedSeconds >= 0.6
            if !confident { return .reject(.hallucination) }
        }

        // Whisper's own silence rule (no_speech > 0.6 with low confidence) and very low confidence.
        if let noSpeech = heard.noSpeechProb, let logprob = heard.avgLogprob, noSpeech > 0.6, logprob < -0.8 {
            return .reject(.lowConfidence)
        }
        if let logprob = heard.avgLogprob, logprob < -1.25 { return .reject(.lowConfidence) }

        // The assistant hearing itself.
        if let reply = lastAssistantReply, isEcho(normalized, of: reply) { return .reject(.echo) }

        return .accept(text)
    }

    /// True when the transcript is mostly a run of words from what the assistant just said.
    static func isEcho(_ normalizedTranscript: String, of reply: String) -> Bool {
        let words = normalizedTranscript.split(separator: " ").map(String.init)
        guard words.count >= 3 else { return false }
        let replyWords = normalize(reply).split(separator: " ").map(String.init)
        guard replyWords.count >= 3 else { return false }
        let replySet = Set(replyWords)
        let overlap = Double(words.filter { replySet.contains($0) }.count) / Double(words.count)
        guard overlap >= 0.7 else { return false }
        // Require a shared 3-word phrase so "what's the weather tomorrow" isn't rejected just because
        // the reply used the same common words.
        let trigrams = Set(zip(replyWords, zip(replyWords.dropFirst(), replyWords.dropFirst(2))).map { "\($0) \($1.0) \($1.1)" })
        for i in 0..<(words.count - 2) where trigrams.contains("\(words[i]) \(words[i + 1]) \(words[i + 2])") {
            return true
        }
        return false
    }

    static func normalize(_ text: String) -> String {
        let lowered = text.lowercased()
        let kept = lowered.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) || $0 == "'" ? Character($0) : " " }
        return String(kept).split(separator: " ").joined(separator: " ")
    }
}
