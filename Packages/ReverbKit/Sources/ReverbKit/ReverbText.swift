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

    private static let closers = try! NSRegularExpression(pattern: #"["'”’»)\]}]+$"#)
    private static let endOfSentence = try! NSRegularExpression(pattern: #"[.?!;…|।॥¿¡。．！？；]"#)
    private static let pause = try! NSRegularExpression(pattern: #"[,:—«»、，：〜～]"#)

    private static func lastMark(_ word: String) -> String {
        let ns = word as NSString
        let stripped = closers.stringByReplacingMatches(in: word, range: NSRange(location: 0, length: ns.length), withTemplate: "")
        return String(stripped.suffix(1))
    }

    private static func splitAfter(_ words: [String], boundary: NSRegularExpression) -> [[String]] {
        var runs: [[String]] = [[]]
        for word in words {
            runs[runs.count - 1].append(word)
            let mark = lastMark(word)
            if !mark.isEmpty, boundary.firstMatch(in: mark, range: NSRange(location: 0, length: (mark as NSString).length)) != nil {
                runs.append([])
            }
        }
        return runs.filter { !$0.isEmpty }
    }

    /// Greedy split into chunks of at most `maxDuration` seconds: whole sentences first,
    /// then other punctuation, then words. Joined with spaces, the chunks give back the text.
    public static func partition(_ text: String, maxDuration: Double, duration: (String) -> Double, fits extra: ((String) -> Bool)? = nil) -> [String] {
        func fits(_ words: [String]) -> Bool {
            let chunk = words.joined(separator: " ")
            return duration(chunk) <= maxDuration && (extra?(chunk) ?? true)
        }
        let boundaries = [endOfSentence, pause]
        let words = text.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        var queue: [(words: [String], level: Int)] = splitAfter(words, boundary: endOfSentence).map { ($0, 0) }
        var chunks: [String] = []
        var current: [String] = []

        while !queue.isEmpty {
            let unit = queue.removeFirst()
            if fits(current + unit.words) {
                current += unit.words
            } else if !current.isEmpty {
                chunks.append(current.joined(separator: " "))
                current = []
                queue.insert(unit, at: 0)
            } else if unit.words.count == 1 {
                chunks.append(unit.words[0])
            } else {
                var level = unit.level + 1
                var pieces = level < boundaries.count ? splitAfter(unit.words, boundary: boundaries[level]) : []
                if pieces.count < 2 {
                    level = boundaries.count
                    pieces = unit.words.map { [$0] }
                }
                queue.insert(contentsOf: pieces.map { ($0, level) }, at: 0)
            }
        }
        if !current.isEmpty { chunks.append(current.joined(separator: " ")) }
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
