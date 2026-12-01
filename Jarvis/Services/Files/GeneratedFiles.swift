import Foundation

/// Documents the agent makes for the user (HTML reports, charts, pages), stored in
/// `Documents/Generated` with a small index of titles.
enum GeneratedFiles {
    struct File: Identifiable, Hashable, Codable, Sendable {
        var id: String
        var title: String
        var filename: String
        var created: Date

        var url: URL { GeneratedFiles.directory.appending(path: filename) }
    }

    static var directory: URL {
        let dir = URL.documentsDirectory.appending(path: "Generated", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static var indexURL: URL { directory.appending(path: "index.json") }
    private static let lock = NSLock()

    private static func loadIndex() -> [String: File] {
        guard let data = try? Data(contentsOf: indexURL) else { return [:] }
        return (try? JSONDecoder().decode([String: File].self, from: data)) ?? [:]
    }

    /// Saves an HTML document. Adds a viewport and `<title>` when missing so it renders well on a phone.
    static func saveHTML(title: String, html: String) throws -> File {
        let id = String(UUID().uuidString.prefix(8)).lowercased()
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Document" : title
        let slug = String(cleanTitle.lowercased().map { $0.isLetter || $0.isNumber ? $0 : "-" })
            .split(separator: "-").prefix(6).joined(separator: "-")
        let file = File(id: id, title: cleanTitle, filename: "\(slug.isEmpty ? "document" : slug)-\(id).html", created: Date())
        let contents = Data(normalizedHTML(html, title: cleanTitle).utf8)
        try Task.checkCancellation()
        try contents.write(to: file.url, options: .atomic)
        lock.withLock {
            var index = loadIndex()
            index[id] = file
            if let data = try? JSONEncoder().encode(index) { try? data.write(to: indexURL, options: .atomic) }
        }
        return file
    }

    static func file(id: String) -> File? {
        lock.withLock { loadIndex()[id] }
    }

    static func normalizedHTML(_ html: String, title: String) -> String {
        var doc = html.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = doc.lowercased()
        // Swift's Unicode substring search is expensive over a large generated report. For
        // all-ASCII markup, a byte search gives the same result for these ASCII markers.
        let ascii = lower.utf8.allSatisfy { $0 < 128 } ? Data(lower.utf8) : nil
        func contains(_ marker: String) -> Bool {
            if let ascii { return ascii.range(of: Data(marker.utf8)) != nil }
            return lower.contains(marker)
        }
        let escapedTitle = title.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
        let viewportMarker = #"name="viewport""#
        let viewport = #"<meta name="viewport" content="width=device-width, initial-scale=1">"#
        if !contains("<html") {
            let addViewport = !contains(viewportMarker) && !escapedTitle.lowercased().contains(viewportMarker)
            return """
            <!doctype html>
            <html><head>\(addViewport ? viewport : "")<meta charset="utf-8"><title>\(escapedTitle)</title></head>
            <body>
            \(doc)
            </body></html>
            """
        }
        var head = ""
        if !contains("charset") { head += #"<meta charset="utf-8">"# }
        if !contains(viewportMarker) { head += viewport }
        if !contains("<title") { head += "<title>\(escapedTitle)</title>" }
        guard !head.isEmpty else { return doc }
        if let range = doc.range(of: "<head>", options: .caseInsensitive) {
            doc.insert(contentsOf: head, at: range.upperBound)
        } else if let range = doc.range(of: #"<html[^>]*>"#, options: [.regularExpression, .caseInsensitive]) {
            doc.insert(contentsOf: "<head>\(head)</head>", at: range.upperBound)
        }
        return doc
    }

    /// The creation tool prefixes its result with the saved file's id, before the document title.
    static func ids(inToolOutput output: String) -> [String] {
        guard let match = output.prefixMatch(of: /\[file:([a-z0-9]{4,12})\]/) else { return [] }
        return [String(match.output.1)]
    }
}
