import Foundation

/// A self-contained byte-level BPE tokenizer for Reverb's `tokenizer.json`
/// (Qwen2 style: NFC normalizer, regex split pre-tokenizer, GPT-2 byte mapping,
/// BPE merges, added tokens matched literally before anything else).
///
/// Only encoding is implemented; Reverb never decodes text.
public final class ReverbTokenizer: Sendable {
    private let vocab: [String: Int32]
    private let mergeRanks: [String: Int]
    /// Added tokens, longest first so the literal match is leftmost-longest.
    private let addedTokens: [(content: String, id: Int32)]
    private let splitPattern: NSRegularExpression
    private let byteEncoder: [Character]
    private let cache = TokenCache()

    public enum TokenizerError: Error, CustomStringConvertible {
        case malformed(String)
        public var description: String {
            switch self { case .malformed(let what): "tokenizer.json: \(what)" }
        }
    }

    public convenience init(url: URL) throws {
        try self.init(data: Data(contentsOf: url, options: .mappedIfSafe))
    }

    public init(data: Data) throws {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let model = root["model"] as? [String: Any],
              let vocabJSON = model["vocab"] as? [String: Any],
              let merges = model["merges"] as? [Any]
        else { throw TokenizerError.malformed("missing model.vocab / model.merges") }

        var vocab = [String: Int32](minimumCapacity: vocabJSON.count)
        for (token, id) in vocabJSON {
            guard let id = (id as? NSNumber)?.int32Value else { continue }
            vocab[token] = id
        }

        var ranks = [String: Int](minimumCapacity: merges.count)
        for (rank, merge) in merges.enumerated() {
            if let pair = merge as? [String], pair.count == 2 {
                ranks[pair[0] + " " + pair[1]] = rank
            } else if let joined = merge as? String {
                ranks[joined] = rank
            }
        }

        var added: [(String, Int32)] = []
        for entry in root["added_tokens"] as? [[String: Any]] ?? [] {
            guard let content = entry["content"] as? String,
                  let id = (entry["id"] as? NSNumber)?.int32Value else { continue }
            added.append((content, id))
            vocab[content] = id
        }
        added.sort { $0.0.utf16.count > $1.0.utf16.count }

        // The pre-tokenizer's Split regex; fall back to Qwen2's if the file has another shape.
        var pattern = #"(?i:'s|'t|'re|'ve|'m|'ll|'d)|[^\r\n\p{L}\p{N}]?\p{L}+|\p{N}| ?[^\s\p{L}\p{N}]+[\r\n]*|\s*[\r\n]+|\s+(?!\S)|\s+"#
        if let pre = root["pre_tokenizer"] as? [String: Any] {
            let candidates = (pre["pretokenizers"] as? [[String: Any]] ?? []) + [pre]
            for candidate in candidates where candidate["type"] as? String == "Split" {
                if let regex = (candidate["pattern"] as? [String: Any])?["Regex"] as? String {
                    pattern = regex
                }
            }
        }

        self.vocab = vocab
        self.mergeRanks = ranks
        self.addedTokens = added
        self.splitPattern = try NSRegularExpression(pattern: pattern)
        self.byteEncoder = Self.makeByteEncoder()
    }

    /// Token ids of `text`, exactly as HF `tokenizers` encodes it (no special tokens added).
    public func encode(_ text: String) -> [Int32] {
        var ids: [Int32] = []
        for segment in splitAddedTokens(text) {
            switch segment {
            case .added(let id): ids.append(id)
            case .text(let raw): encodeOrdinary(raw, into: &ids)
            }
        }
        return ids
    }

    // MARK: - Added tokens

    private enum Segment { case text(String), added(Int32) }

    private func splitAddedTokens(_ text: String) -> [Segment] {
        guard !addedTokens.isEmpty, text.contains("<") else { return [.text(text)] }
        var segments: [Segment] = []
        var pending = ""
        var index = text.startIndex
        outer: while index < text.endIndex {
            if text[index] == "<" {
                for token in addedTokens where text[index...].hasPrefix(token.content) {
                    if !pending.isEmpty { segments.append(.text(pending)); pending = "" }
                    segments.append(.added(token.id))
                    index = text.index(index, offsetBy: token.content.count)
                    continue outer
                }
            }
            pending.append(text[index])
            index = text.index(after: index)
        }
        if !pending.isEmpty { segments.append(.text(pending)) }
        return segments
    }

    // MARK: - Ordinary text

    private func encodeOrdinary(_ raw: String, into ids: inout [Int32]) {
        let text = raw.precomposedStringWithCanonicalMapping  // NFC
        let ns = text as NSString
        var cursor = 0
        let matches = splitPattern.matches(in: text, range: NSRange(location: 0, length: ns.length))
        for match in matches {
            // "Isolated": text between matches is a piece of its own too.
            if match.range.location > cursor {
                encodePiece(ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor)), into: &ids)
            }
            encodePiece(ns.substring(with: match.range), into: &ids)
            cursor = match.range.location + match.range.length
        }
        if cursor < ns.length {
            encodePiece(ns.substring(from: cursor), into: &ids)
        }
    }

    private func encodePiece(_ piece: String, into ids: inout [Int32]) {
        guard !piece.isEmpty else { return }
        if let cached = cache.get(piece) {
            ids.append(contentsOf: cached)
            return
        }
        let mapped = String(piece.utf8.map { byteEncoder[Int($0)] })
        var result: [Int32] = []
        for symbol in bpe(mapped) {
            if let id = vocab[symbol] {
                result.append(id)
            } else {
                // Unknown merge result: fall back to the single byte-characters.
                for ch in symbol { if let id = vocab[String(ch)] { result.append(id) } }
            }
        }
        cache.set(piece, result)
        ids.append(contentsOf: result)
    }

    private func bpe(_ word: String) -> [String] {
        var symbols = word.map { String($0) }
        guard symbols.count > 1 else { return symbols }
        while symbols.count > 1 {
            var bestRank = Int.max
            var bestIndex = -1
            for i in 0..<(symbols.count - 1) {
                if let rank = mergeRanks[symbols[i] + " " + symbols[i + 1]], rank < bestRank {
                    bestRank = rank
                    bestIndex = i
                }
            }
            guard bestIndex >= 0 else { break }
            let first = symbols[bestIndex], second = symbols[bestIndex + 1]
            var merged: [String] = []
            merged.reserveCapacity(symbols.count)
            var i = 0
            while i < symbols.count {
                if i < symbols.count - 1, symbols[i] == first, symbols[i + 1] == second {
                    merged.append(first + second)
                    i += 2
                } else {
                    merged.append(symbols[i])
                    i += 1
                }
            }
            symbols = merged
        }
        return symbols
    }

    /// GPT-2's reversible byte → printable unicode mapping.
    private static func makeByteEncoder() -> [Character] {
        var bytes = Array(33...126) + Array(161...172) + Array(174...255)
        var chars = bytes
        var extra = 0
        for b in 0..<256 where !bytes.contains(b) {
            bytes.append(b)
            chars.append(256 + extra)
            extra += 1
        }
        var table = [Character](repeating: " ", count: 256)
        for (b, c) in zip(bytes, chars) {
            table[b] = Character(Unicode.Scalar(UInt32(c))!)
        }
        return table
    }
}

/// A small thread-safe memo of encoded pieces.
private final class TokenCache: @unchecked Sendable {
    private var storage: [String: [Int32]] = [:]
    private let lock = NSLock()

    func get(_ key: String) -> [Int32]? {
        lock.lock(); defer { lock.unlock() }
        return storage[key]
    }

    func set(_ key: String, _ value: [Int32]) {
        lock.lock(); defer { lock.unlock() }
        if storage.count > 20_000 { storage.removeAll(keepingCapacity: true) }
        storage[key] = value
    }
}
