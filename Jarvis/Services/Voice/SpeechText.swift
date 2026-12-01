import Foundation

/// Turns streamed assistant markdown into speakable sentence chunks.
struct SentenceChunker {
    private var filter = SpeechLineFilter()
    private var buffer = ""
    private var emitted = 0
    private var inCodeBlock = false

    /// Minimum characters before we cut: tiny first chunk for low latency, larger later for prosody.
    private var minLength: Int { emitted == 0 ? 12 : 60 }
    private let maxLength = 280

    mutating func append(_ delta: String) -> [String] {
        buffer += filter.feed(delta)
        var chunks: [String] = []
        while let cut = nextCut() {
            let piece = String(buffer[..<cut])
            buffer = String(buffer[cut...])
            if let speakable = clean(piece) { chunks.append(speakable); emitted += 1 }
        }
        return chunks
    }

    mutating func flush() -> [String] {
        let rest = buffer + filter.finish()
        buffer = ""
        if let speakable = clean(rest) { emitted += 1; return [speakable] }
        return []
    }

    private static let abbreviations: Set<String> = [
        "mr", "mrs", "ms", "dr", "st", "vs", "etc", "e.g", "i.e", "jr", "sr", "no", "approx",
    ]

    private func nextCut() -> String.Index? {
        guard buffer.utf8.count >= minLength else { return nil }
        var lastSoftBreak: String.Index?
        var lastSpaceAfter: String.Index?
        var idx = buffer.startIndex
        let end = buffer.endIndex
        var i = 0
        while idx < end {
            let c = buffer[idx]
            let nextIdx = buffer.index(after: idx)
            let next: Character? = nextIdx < end ? buffer[nextIdx] : nil
            if c == "\n", i >= minLength - 1 { return nextIdx }
            if (c == "." || c == "!" || c == "?"), let next, next.isWhitespace, i + 1 >= minLength,
               !isAbbreviation(in: buffer, dotIndex: idx) {
                return nextIdx
            }
            if (c == "," || c == ";" || c == ":" || c == "—"), let next, next.isWhitespace {
                lastSoftBreak = nextIdx
                // First chunk: a clause is enough to start talking sooner.
                if emitted == 0, i + 1 >= 40 { return nextIdx }
            }
            if i >= maxLength {
                return lastSoftBreak ?? lastSpaceAfter ?? idx
            }
            if c == " " { lastSpaceAfter = nextIdx }
            idx = nextIdx
            i += 1
        }
        return nil
    }

    private func isAbbreviation(in text: String, dotIndex: String.Index) -> Bool {
        guard text[dotIndex] == "." else { return false }
        var start = dotIndex
        var letterCount = 0
        while start > text.startIndex {
            let prev = text.index(before: start)
            guard text[prev].isLetter else { break }
            start = prev
            letterCount += 1
        }
        if letterCount == 1, start > text.startIndex, text[text.index(before: start)] == "." {
            return true
        }
        guard letterCount > 0, letterCount <= 6 else { return false }
        return Self.abbreviations.contains(text[start..<dotIndex].lowercased())
    }

    private mutating func clean(_ text: String) -> String? {
        if !inCodeBlock, !text.contains("```") {
            let speakable = SpeechText.speakable(text)
            return speakable.isEmpty ? nil : speakable
        }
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

/// Drops whole markdown lines that are shown but shouldn't be read aloud — code blocks, table rows,
/// image lines and horizontal rules — from streamed text, deciding as soon as a line's start is known.
struct SpeechLineFilter {
    private var lineStart = ""
    private var decided: Bool? // nil: undecided, true: speak this line, false: skip it
    private var lineIsFence = false
    private var inCodeBlock = false

    mutating func feed(_ delta: String) -> String {
        var out = ""
        for c in delta {
            if c == "\n" {
                if decided == nil { out += decide(final: true) }
                if lineIsFence { inCodeBlock.toggle() }
                if decided == true { out.append("\n") }
                lineStart = ""
                decided = nil
                lineIsFence = false
                continue
            }
            switch decided {
            case nil:
                lineStart.append(c)
                out += decide(final: false)
            case true?:
                out.append(c)
            case false?:
                break
            }
        }
        return out
    }

    mutating func finish() -> String {
        let out = decided == nil ? decide(final: true) : ""
        lineStart = ""
        decided = nil
        return out
    }

    /// Returns the buffered line start if the line turns out to be speakable.
    private mutating func decide(final: Bool) -> String {
        let trimmed = lineStart.drop { $0 == " " || $0 == "\t" }
        guard let first = trimmed.first else {
            if final { decided = !inCodeBlock; return decided == true ? lineStart : "" }
            return ""
        }
        // Wait for enough characters to tell `|`, `![`, ``` and `---` lines apart from prose.
        let needed: Int = switch first {
        case "`", "-", "*", "_": 3
        case "!": 2
        default: 1
        }
        if trimmed.count < needed && !final { return "" }
        if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
            lineIsFence = true
            decided = false
        } else if inCodeBlock || first == "|" || trimmed.hasPrefix("![") {
            decided = false
        } else if ["---", "***", "___"].contains(String(trimmed.prefix(3))), trimmed.allSatisfy({ "-*_ ".contains($0) }) || trimmed.count == 3 {
            decided = false
        } else {
            decided = true
        }
        return decided == true ? lineStart : ""
    }
}

enum SpeechText {
    private static let markdownImageRegex = try! NSRegularExpression(pattern: #"!\[[^\]]*\]\([^)]*\)"#)
    private static let markdownLinkRegex = try! NSRegularExpression(pattern: #"\[([^\]]+)\]\([^)]+\)"#)
    private static let bareURLRegex = try! NSRegularExpression(pattern: #"https?://\S+"#)
    private static let headingRegex = try! NSRegularExpression(pattern: #"(^|\s)#{1,6}\s"#)
    private static let bulletRegex = try! NSRegularExpression(pattern: #"(^|\s)[-*•]\s+"#)
    private static let quoteRegex = try! NSRegularExpression(pattern: #"(^|\s)>\s"#)
    private static let whitespaceRegex = try! NSRegularExpression(pattern: #"\s+"#)

    private static func replace(_ regex: NSRegularExpression, in s: String, with template: String) -> String {
        regex.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: template)
    }

    /// Strips markdown and other things that sound bad when read aloud.
    static func speakable(_ text: String) -> String {
        var s = text
        // ![alt](url) -> nothing (images are shown, not read)
        if s.contains("![") { s = replace(markdownImageRegex, in: s, with: "") }
        // [label](url) -> label
        if s.contains("](") { s = replace(markdownLinkRegex, in: s, with: "$1") }
        // bare URLs -> "a link"
        if s.contains("://") { s = replace(bareURLRegex, in: s, with: "a link") }
        // headings, bullets, quotes
        if s.contains("#") { s = replace(headingRegex, in: s, with: "$1") }
        if s.contains(where: { $0 == "-" || $0 == "*" || $0 == "•" }) { s = replace(bulletRegex, in: s, with: "$1") }
        if s.contains(">") { s = replace(quoteRegex, in: s, with: "$1") }
        // emphasis / inline code / tables
        if s.contains(where: { $0 == "*" || $0 == "_" || $0 == "`" || $0 == "|" || $0 == "~" }) {
            for token in ["**", "__", "`", "*", "|", "~~"] where s.contains(token) {
                s = s.replacingOccurrences(of: token, with: "")
            }
        }
        if s.contains("\n") || s.contains("\t") || s.contains("  ") {
            s = replace(whitespaceRegex, in: s, with: " ")
        }
        s = s.trimmingCharacters(in: .whitespacesAndNewlines)
        // Must contain something pronounceable.
        return s.rangeOfCharacter(from: .alphanumerics) == nil ? "" : s
    }
}
