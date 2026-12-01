import Foundation

/// Block-level markdown as assistants write it: headings, paragraphs, lists, quotes, code, tables,
/// images and rules. Inline styling (bold, italics, code, links) is left to `AttributedString`.
enum MarkdownBlock: Hashable {
    case heading(level: Int, text: String)
    case paragraph(String)
    case listItem(marker: String, level: Int, text: String)
    case quote(String)
    case code(language: String, code: String)
    case table(header: [String], rows: [[String]])
    case image(alt: String, url: String)
    case rule
}

@MainActor
enum Markdown {
    /// Quick check so plain spoken replies skip block parsing.
    static func needsBlocks(_ text: String) -> Bool {
        text.contains("\n") || text.contains("![") || text.hasPrefix("#") || text.hasPrefix("- ") || text.hasPrefix("* ")
            || text.hasPrefix("|") || text.hasPrefix("```") || text.hasPrefix(">")
    }

    /// The blocks of `text`, remembered per text: a bubble's body runs every time the transcript
    /// re-renders or scrolls it back in, far more often than its text changes.
    static func blocks(_ text: String) -> [MarkdownBlock] {
        blockCache.value(for: text) { parse(text) }
    }

    /// Inline markdown (bold, italics, code, links); falls back to the raw text. Remembered per text.
    static func inline(_ text: String) -> AttributedString {
        inlineCache.value(for: text) {
            let hasSyntax = text.utf8.contains { byte in
                switch byte {
                case 42, 95, 96, 91, 126, 60, 58: true // * _ ` [ ~ < :
                default: false
                }
            }
            guard hasSyntax else { return AttributedString(text) }
            return (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
                ?? AttributedString(text)
        }
    }

    private static let blockCache = MemoCache<[MarkdownBlock]>(countLimit: 400, costLimit: 2 << 20)
    private static let inlineCache = MemoCache<AttributedString>(countLimit: 4_000, costLimit: 2 << 20)

    // Compiled once: a regex literal evaluated inside the line loop is rebuilt for every line.
    private static let headingPattern = /(#{1,6})\s+(.+?)\s*#*/
    private static let listItemPattern = /(\s*)([-*+•]|\d{1,3}[.)])\s+(.*)/
    private static let imagePattern = /!\[([^\]]*)\]\(\s*<?([^)\s>]+)>?(?:\s+"[^"]*")?\s*\)/

    /// Parses `text` into blocks (no caching).
    private static func parse(_ text: String) -> [MarkdownBlock] {
        var blocks: [MarkdownBlock] = []
        var paragraph: [String] = []
        var quote: [String] = []
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var i = 0

        func flushParagraph() {
            guard !paragraph.isEmpty else { return }
            appendText(paragraph.joined(separator: "\n"), into: &blocks) { .paragraph($0) }
            paragraph = []
        }
        func flushQuote() {
            guard !quote.isEmpty else { return }
            blocks.append(.quote(quote.joined(separator: "\n")))
            quote = []
        }
        func flushAll() { flushParagraph(); flushQuote() }

        while i < lines.count {
            let line = lines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            // Fenced code (an unterminated fence while streaming takes the rest).
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                flushAll()
                let fence = String(trimmed.prefix(3))
                let language = trimmed.dropFirst(3).trimmingCharacters(in: .whitespaces).lowercased()
                var code: [String] = []
                i += 1
                while i < lines.count, !lines[i].trimmingCharacters(in: .whitespaces).hasPrefix(fence) {
                    code.append(lines[i])
                    i += 1
                }
                blocks.append(.code(language: language, code: code.joined(separator: "\n")))
                i += 1
                continue
            }
            if trimmed.isEmpty { flushAll(); i += 1; continue }

            // Tables: consecutive lines starting with "|".
            if trimmed.hasPrefix("|") {
                flushAll()
                var rows: [[String]] = []
                while i < lines.count, lines[i].trimmingCharacters(in: .whitespaces).hasPrefix("|") {
                    let row = lines[i].trimmingCharacters(in: .whitespaces)
                    if !isTableSeparator(row) { rows.append(cells(row)) }
                    i += 1
                }
                if rows.count >= 2 {
                    blocks.append(.table(header: rows[0], rows: Array(rows.dropFirst())))
                } else if let only = rows.first {
                    blocks.append(.paragraph(only.joined(separator: " · ")))
                }
                continue
            }
            // The cheap first-character checks spare ordinary prose lines a regex match each.
            if trimmed.hasPrefix("#"), let heading = trimmed.wholeMatch(of: headingPattern) {
                flushAll()
                blocks.append(.heading(level: heading.output.1.count, text: String(heading.output.2)))
                i += 1
                continue
            }
            if let marker = trimmed.first, marker == "-" || marker == "*" || marker == "_",
               trimmed.count >= 3, trimmed.allSatisfy({ $0 == marker || $0 == " " }) {
                flushAll()
                blocks.append(.rule)
                i += 1
                continue
            }
            if startsLikeListItem(line), let item = line.wholeMatch(of: listItemPattern) {
                flushAll()
                let indent = item.output.1.reduce(0) { $0 + ($1 == "\t" ? 4 : 1) }
                let raw = String(item.output.2)
                let marker = raw.first?.isNumber == true ? raw.replacingOccurrences(of: ")", with: ".") : "•"
                var text = String(item.output.3)
                if text.hasPrefix("[ ] ") { text = "☐ " + text.dropFirst(4) }
                if text.hasPrefix("[x] ") || text.hasPrefix("[X] ") { text = "☑︎ " + text.dropFirst(4) }
                appendText(text, into: &blocks) { .listItem(marker: marker, level: min(indent / 2, 3), text: $0) }
                i += 1
                continue
            }
            if trimmed.hasPrefix(">") {
                flushParagraph()
                quote.append(String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces))
                i += 1
                continue
            }
            flushQuote()
            paragraph.append(line)
            i += 1
        }
        flushAll()
        return blocks
    }

    /// Whether the first non-space character could open a list item (a bullet or a number).
    private static func startsLikeListItem(_ line: String) -> Bool {
        guard let first = line.first(where: { !$0.isWhitespace }) else { return false }
        return first == "-" || first == "*" || first == "+" || first == "•" || first.isNumber
    }

    /// Adds a text block, pulling any `![alt](url)` images out into their own blocks after it.
    private static func appendText(_ text: String, into blocks: inout [MarkdownBlock], make: (String) -> MarkdownBlock) {
        guard text.contains("![") else { blocks.append(make(text)); return }
        let images = text.matches(of: imagePattern)
        guard !images.isEmpty else { blocks.append(make(text)); return }
        var rest = text
        for image in images.reversed() { rest.removeSubrange(image.range) }
        let remaining = rest.trimmingCharacters(in: .whitespacesAndNewlines)
        if !remaining.isEmpty { blocks.append(make(remaining)) }
        for image in images {
            blocks.append(.image(alt: String(image.output.1), url: String(image.output.2)))
        }
    }

    private static func isTableSeparator(_ row: String) -> Bool {
        row.allSatisfy { "|:- \t".contains($0) } && row.contains("-")
    }

    private static func cells(_ row: String) -> [String] {
        var body = Substring(row)
        if body.hasPrefix("|") { body = body.dropFirst() }
        if body.hasSuffix("|") { body = body.dropLast() }
        return body.split(separator: "|", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
    }
}

/// Reuses parsed replies and text runs. The system trims the cache under memory pressure.
private final class MemoCache<Value> {
    private final class Entry {
        let value: Value
        init(_ value: Value) { self.value = value }
    }

    private let storage = NSCache<NSString, Entry>()

    /// `costLimit` is in UTF-8 bytes of key text.
    init(countLimit: Int, costLimit: Int) {
        storage.countLimit = countLimit
        storage.totalCostLimit = costLimit
    }

    func value(for key: String, make: () -> Value) -> Value {
        let cacheKey = key as NSString
        if let hit = storage.object(forKey: cacheKey) { return hit.value }
        let value = make()
        storage.setObject(Entry(value), forKey: cacheKey, cost: key.utf8.count)
        return value
    }
}
