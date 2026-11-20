import Foundation
import SwiftData

/// Client for the skills.sh open skills directory (https://skills.sh), using the same public
/// endpoints as the `skills` CLI (`npx skills find` / `npx skills add`):
/// - `GET /api/search?q=<query>&limit=<n>` → ranked results
/// - `GET /api/download/<owner>/<repo>/<skill>` → every file in the skill (SKILL.md + references)
enum SkillsDirectory {
    static let base = URL(string: "https://skills.sh")!

    struct Result: Identifiable, Hashable, Sendable, Decodable {
        /// "owner/repo/skill"
        let id: String
        let source: String
        let skillId: String
        let name: String
        let installs: Int

        var pageURL: URL { base.appending(path: id) }
        var owner: String { String(source.split(separator: "/").first ?? "") }
    }

    struct Package: Sendable {
        let id: String
        let name: String
        let description: String
        let instructions: String
        /// Other bundled files (path → contents), excluding SKILL.md.
        let files: [String: String]
    }

    static let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 25
        config.httpAdditionalHeaders = ["User-Agent": "Jarvis-iOS/1.0 (+skills.sh client)"]
        return URLSession(configuration: config)
    }()

    static func search(_ query: String, limit: Int = 25) async throws -> [Result] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard q.count >= 2 else { return [] }
        var components = URLComponents(url: base.appending(path: "api/search"), resolvingAgainstBaseURL: false)!
        components.queryItems = [.init(name: "q", value: q), .init(name: "limit", value: String(limit))]
        let (data, response) = try await session.data(from: components.url!)
        try check(response, data)
        struct Payload: Decodable { let skills: [Result] }
        return try JSONDecoder().decode(Payload.self, from: data).skills
    }

    /// Downloads a skill ("owner/repo/skill") and parses its SKILL.md.
    static func download(_ id: String) async throws -> Package {
        let parts = id.split(separator: "/").map(String.init)
        guard parts.count >= 3 else { throw SkillError.invalid("Skill ids look like owner/repo/skill.") }
        let url = base.appending(path: "api/download").appending(path: parts[0]).appending(path: parts[1])
            .appending(path: parts[2...].joined(separator: "/"))
        let (data, response) = try await session.data(from: url)
        try check(response, data)
        struct File: Decodable { let path: String; let contents: String }
        struct Payload: Decodable { let files: [File] }
        let files = try JSONDecoder().decode(Payload.self, from: data).files
        guard let skillFile = files.first(where: { $0.path.lowercased() == "skill.md" })
                ?? files.first(where: { $0.path.lowercased().hasSuffix("/skill.md") }) else {
            throw SkillError.invalid("The skill has no SKILL.md.")
        }
        let parsed = SkillMarkdown.parse(skillFile.contents)
        var others: [String: String] = [:]
        var budget = 400_000 // keep the store small; skip binaries and huge bundles
        for file in files where file.path != skillFile.path && !file.path.lowercased().hasPrefix("license") {
            guard file.contents.utf8.count <= budget else { continue }
            others[file.path] = file.contents
            budget -= file.contents.utf8.count
        }
        return Package(id: id, name: parsed.name ?? parts[2], description: parsed.description ?? "",
                       instructions: parsed.body, files: others)
    }

    /// Installs (or updates) a downloaded skill and enables it for the given assistants.
    @MainActor
    @discardableResult
    static func install(_ package: Package, installs: Int = 0, for assistants: [Assistant], context: ModelContext) -> Skill {
        let existing = (try? context.fetch(FetchDescriptor<Skill>()))?.first { $0.sourceID == package.id }
        let skill = existing ?? Skill(name: SkillMarkdown.slug(package.name), summary: package.description,
                                      instructions: package.instructions, origin: "skills.sh")
        skill.summary = package.description
        skill.instructions = package.instructions
        skill.files = package.files
        skill.sourceID = package.id
        skill.installs = installs
        skill.updatedAt = Date()
        if existing == nil { context.insert(skill) }
        for assistant in assistants where !assistant.skillIDs.contains(skill.id) {
            assistant.skillIDs.append(skill.id)
        }
        try? context.save()
        return skill
    }

    private static func check(_ response: URLResponse, _ data: Data) throws {
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            let message = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String
            throw SkillError.http(status, message ?? String(decoding: data.prefix(160), as: UTF8.self))
        }
    }
}

enum SkillError: LocalizedError {
    case invalid(String)
    case http(Int, String)
    case notFound(String)

    var errorDescription: String? {
        switch self {
        case .invalid(let message): message
        case .http(404, _): "That skill wasn't found on skills.sh."
        case .http(let status, let message): "skills.sh error (HTTP \(status)): \(message)"
        case .notFound(let name): "No skill named \"\(name)\"."
        }
    }
}

/// SKILL.md parsing/formatting (YAML frontmatter subset: scalars, quoted strings, folded blocks).
enum SkillMarkdown {
    struct Parsed { var name: String?; var description: String?; var body: String }

    static func parse(_ text: String) -> Parsed {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        guard normalized.hasPrefix("---\n"),
              let end = normalized.range(of: "\n---", range: normalized.index(normalized.startIndex, offsetBy: 4)..<normalized.endIndex) else {
            return Parsed(name: nil, description: nil, body: normalized.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        let header = normalized[normalized.index(normalized.startIndex, offsetBy: 4)..<end.lowerBound]
        var body = String(normalized[end.upperBound...])
        if let newline = body.firstIndex(of: "\n") { body = String(body[body.index(after: newline)...]) } else { body = "" }

        var fields: [String: String] = [:]
        var currentKey: String?
        var block: [String] = []
        func flush() {
            if let key = currentKey, !block.isEmpty { fields[key] = block.joined(separator: " ") }
            block = []
        }
        for raw in header.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(raw)
            if line.hasPrefix(" ") || line.hasPrefix("\t") {
                if currentKey != nil { block.append(line.trimmingCharacters(in: .whitespaces)) }
                continue
            }
            flush()
            guard let colon = line.firstIndex(of: ":") else { currentKey = nil; continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces)
            var value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            currentKey = key
            if value == ">" || value == "|" || value == ">-" || value == "|-" { continue }
            if value.count >= 2, let first = value.first, first == "\"" || first == "'", value.last == first {
                value = String(value.dropFirst().dropLast())
                    .replacingOccurrences(of: "\\\"", with: "\"").replacingOccurrences(of: "\\\\", with: "\\")
            }
            fields[key] = value
            currentKey = value.isEmpty ? key : nil
        }
        flush()
        return Parsed(name: fields["name"], description: fields["description"],
                      body: body.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Lowercase hyphenated slug (Agent Skills naming: a–z, 0–9, hyphens, ≤ 64 chars).
    static func slug(_ name: String) -> String {
        let lowered = name.lowercased().folding(options: .diacriticInsensitive, locale: .current)
        var out = ""
        var lastHyphen = false
        for ch in lowered {
            if ch.isLetter || ch.isNumber, ch.isASCII { out.append(ch); lastHyphen = false }
            else if !lastHyphen, !out.isEmpty { out.append("-"); lastHyphen = true }
        }
        while out.hasSuffix("-") { out.removeLast() }
        return String(out.prefix(64)).isEmpty ? "skill" : String(out.prefix(64))
    }
}
