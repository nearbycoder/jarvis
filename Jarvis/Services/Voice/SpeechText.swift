import Foundation

/// Turns streamed assistant markdown into speakable sentence chunks.
struct SentenceChunker {
    private var buffer = ""
    private var emitted = 0
    private var inCodeBlock = false

    /// Minimum characters before we cut: tiny first chunk for low latency, larger later for prosody.
    private var minLength: Int { emitted == 0 ? 12 : 60 }
    private let maxLength = 280

    mutating func append(_ delta: String) -> [String] {
        buffer += delta
        var chunks: [String] = []
        while let cut = nextCut() {
            let piece = String(buffer[..<cut])
            buffer = String(buffer[cut...])
            if let speakable = clean(piece) { chunks.append(speakable); emitted += 1 }
        }
        return chunks
    }

    mutating func flush() -> [String] {
        let rest = buffer
        buffer = ""
        if let speakable = clean(rest) { emitted += 1; return [speakable] }
        return []
    }

    private func nextCut() -> String.Index? {
        let chars = Array(buffer)
        guard chars.count >= minLength else { return nil }
        var lastSoftBreak: Int?
        var i = 0
        while i < chars.count {
            let c = chars[i]
            let next: Character? = i + 1 < chars.count ? chars[i + 1] : nil
            if c == "\n", i >= minLength - 1 { return buffer.index(buffer.startIndex, offsetBy: i + 1) }
            if ".!?".contains(c), let next, next.isWhitespace, i + 1 >= minLength, !isAbbreviation(chars, at: i) {
                return buffer.index(buffer.startIndex, offsetBy: i + 1)
            }
            if ",;:—".contains(c), let next, next.isWhitespace {
                lastSoftBreak = i + 1
                // First chunk: a clause is enough to start talking sooner.
                if emitted == 0, i + 1 >= 40 { return buffer.index(buffer.startIndex, offsetBy: i + 1) }
            }
            if i >= maxLength {
                let cut = lastSoftBreak ?? (chars[..<i].lastIndex(of: " ").map { $0 + 1 } ?? i)
                return buffer.index(buffer.startIndex, offsetBy: max(cut, 1))
            }
            i += 1
        }
        return nil
    }

    private func isAbbreviation(_ chars: [Character], at index: Int) -> Bool {
        guard chars[index] == "." else { return false }
        var start = index
        while start > 0, chars[start - 1].isLetter { start -= 1 }
        let word = String(chars[start..<index]).lowercased()
        return ["mr", "mrs", "ms", "dr", "st", "vs", "etc", "e.g", "i.e", "jr", "sr", "no", "approx"].contains(word)
            || (word.count == 1 && index >= 2 && chars[index - 2] == ".")
    }

    private mutating func clean(_ text: String) -> String? {
        var lines: [String] = []
        for rawLine in text.components(separatedBy: "\n") {
            if rawLine.trimmingCharacters(in: .whitespaces).hasPrefix("```") { inCodeBlock.toggle(); continue }
            if inCodeBlock { continue }
            lines.append(rawLine)
        }
        let speakable = SpeechText.speakable(lines.joined(separator: " "))
        return speakable.isEmpty ? nil : speakable
    }
}

enum SpeechText {
    /// Strips markdown and other things that sound bad when read aloud.
    static func speakable(_ text: String) -> String {
        var s = text
        // [label](url) -> label
        s = s.replacingOccurrences(of: #"\[([^\]]+)\]\([^)]+\)"#, with: "$1", options: .regularExpression)
        // bare URLs -> "a link"
        s = s.replacingOccurrences(of: #"https?://\S+"#, with: "a link", options: .regularExpression)
        // headings, bullets, quotes
        s = s.replacingOccurrences(of: #"(^|\s)#{1,6}\s"#, with: "$1", options: .regularExpression)
        s = s.replacingOccurrences(of: #"(^|\s)[-*•]\s+"#, with: "$1", options: .regularExpression)
        s = s.replacingOccurrences(of: #"(^|\s)>\s"#, with: "$1", options: .regularExpression)
        // emphasis / inline code / tables
        for token in ["**", "__", "`", "*", "|", "~~"] { s = s.replacingOccurrences(of: token, with: "") }
        s = s.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        s = s.trimmingCharacters(in: .whitespacesAndNewlines)
        // Must contain something pronounceable.
        return s.rangeOfCharacter(from: .alphanumerics) == nil ? "" : s
    }
}
