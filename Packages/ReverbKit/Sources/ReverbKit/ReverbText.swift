import Foundation

/// Prompt construction, length estimation and chunking, ported from
/// react-native-executorch `reverbUtils.ts` / `reverbPartitioner.ts` and the
/// Python `reverb_tts.text`.
public enum ReverbText {
    /// The backbone's prompt: language, then the voice's transcript and the text.
    public static func prompt(language: String, transcript: String, text: String) -> String {
        "<|denoise|><|lang_start|>\(language)<|lang_end|><|instruct_start|>None<|instruct_end|>"
            + "<|text_start|>\(transcript) \(text)<|text_end|>"
    }

    /// Spoken weight by Unicode class: separators 0.2, marks 0, punctuation/symbols 0.5, digits 3.5, the rest 1.
    static func spokenWeight(_ text: String) -> Double {
        var weight = 0.0
        for scalar in text.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .spaceSeparator, .lineSeparator, .paragraphSeparator:
                weight += 0.2
            case .nonspacingMark, .spacingMark, .enclosingMark:
                break
            case .connectorPunctuation, .dashPunctuation, .openPunctuation, .closePunctuation,
                 .initialPunctuation, .finalPunctuation, .otherPunctuation,
                 .mathSymbol, .currencySymbol, .modifierSymbol, .otherSymbol:
                weight += 0.5
            case .decimalNumber, .letterNumber, .otherNumber:
                weight += 3.5
            default:
                weight += 1
            }
        }
        return weight
    }

    /// Codec frames it takes to speak `text` at the reference's pace (Echo's `estimate_frames`).
    public static func estimateTargetFrames(text: String, referenceText: String, referenceFrames: Int) -> Int {
        estimateTargetFrames(text: text, referenceWeight: spokenWeight(referenceText), referenceFrames: referenceFrames)
    }

    static func estimateTargetFrames(text: String, referenceWeight: Double, referenceFrames: Int) -> Int {
        var frames = spokenWeight(text) / max(referenceWeight, 1) * Double(referenceFrames)
        if frames < 50 { frames = 50 * pow(frames / 50, 1.0 / 3.0) }  // short texts get relatively more time
        return max(1, Int(frames.rounded(.down)))
    }

    /// Python's `round`: half to even.
    static func roundHalfEven(_ value: Double) -> Int {
        Int(value.rounded(.toNearestOrEven))
    }

    /// Pause after a chunk by its final punctuation (seconds).
    static func pauseAfter(_ chunk: String) -> Double {
        let closers = CharacterSet(charactersIn: "\"'”’»)]}").union(.whitespacesAndNewlines)
        var end = chunk
        while let last = end.unicodeScalars.last, closers.contains(last) { end.unicodeScalars.removeLast() }
        let mark = end.hasSuffix("...") ? "..." : String(end.suffix(1))
        let pauses: [String: Double] = [".": 375, "?": 500, "!": 250, ";": 400, "...": 1000, ",": 130, ":": 250, "-": 200, "…": 1000]
        return (pauses[mark] ?? 0) / 1000
    }

    private static let closingQuotes = CharacterSet(charactersIn: "\"'”’»)]}")
    private static let endOfSentence = CharacterSet(charactersIn: ".?!;…|।॥¿¡。．！？；")
    private static let pause = CharacterSet(charactersIn: ",:—«»、，：〜～")

    private static func splitAfter(_ words: ArraySlice<Substring>, boundary: CharacterSet) -> [ArraySlice<Substring>] {
        var runs: [ArraySlice<Substring>] = []
        var start = words.startIndex
        for index in words.indices {
            var word = words[index]
            while let last = word.unicodeScalars.last, closingQuotes.contains(last) {
                word.unicodeScalars.removeLast()
            }
            if let last = word.last, last.unicodeScalars.contains(where: boundary.contains) {
                runs.append(words[start...index])
                start = index + 1
            }
        }
        if start < words.endIndex { runs.append(words[start...]) }
        return runs
    }

    /// Greedy split into chunks of at most `maxDuration` seconds: whole sentences first,
    /// then other punctuation, then words. Joined with spaces, the chunks give back the text.
    public static func partition(_ text: String, maxDuration: Double, duration: (String) -> Double, fits extra: ((String) -> Bool)? = nil) -> [String] {
        let words = text.split(whereSeparator: { $0.isWhitespace })[...]
        // Keep the next unit at the end so retrying or subdividing it doesn't shift the rest of the reply.
        var pending = splitAfter(words, boundary: endOfSentence).reversed().map { (words: $0, canSplitAtPause: true) }
        var chunks: [String] = []
        var current = ""

        while let unit = pending.popLast() {
            let text = unit.words.joined(separator: " ")
            let candidate = current.isEmpty ? text : current + " " + text
            if duration(candidate) <= maxDuration && (extra?(candidate) ?? true) {
                current = candidate
            } else if !current.isEmpty {
                chunks.append(current)
                current = ""
                pending.append(unit)
            } else if unit.words.count == 1 {
                chunks.append(text)
            } else {
                let phrases = unit.canSplitAtPause ? splitAfter(unit.words, boundary: pause) : []
                if phrases.count > 1 {
                    pending.append(contentsOf: phrases.reversed().map { ($0, false) })
                } else {
                    pending.append(contentsOf: unit.words.indices.reversed().map { (unit.words[$0...$0], false) })
                }
            }
        }
        if !current.isEmpty { chunks.append(current) }
        return chunks
    }

    /// Text as the model was trained to read it: verbalized, brackets dropped, single spaces.
    public static func prepare(_ text: String, language: String, normalizer: any ReverbTextNormalizing) -> String {
        let verbalized = normalizer.normalize(text, language: language)
        let noBrackets = verbalized.unicodeScalars.filter { !"()[]{}".unicodeScalars.contains($0) }
        return String(String.UnicodeScalarView(noBrackets))
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
    }
}
