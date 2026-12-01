import Foundation

/// Built-in Swift tools offered to every assistant: web search, page fetching and the current time.
enum NativeTools {
    static let userAgent =
        "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"

    /// All built-in tools.
    static func builtIn(session: URLSession = .shared) -> [PiNativeTool] {
        [webSearch(session: session), webFetch(session: session), imageSearch(session: session), createHTMLFile(), currentDateTime()]
    }

    // MARK: web_search

    struct SearchResult: Codable, Equatable, Sendable {
        var title: String
        var url: String
        var snippet: String
    }

    static func webSearch(session: URLSession = .shared) -> PiNativeTool {
        PiNativeTool(
            name: "web_search",
            description: """
            Search the web (DuckDuckGo). Returns the top results with title, URL and snippet. \
            Use it for current events, facts you are unsure about, and anything time-sensitive; \
            follow up with web_fetch to read a page.
            """,
            parameters: """
            {"type":"object","properties":{
              "query":{"type":"string","description":"Search query"},
              "max_results":{"type":"integer","description":"Number of results (1-10, default 6)"}
            },"required":["query"]}
            """
        ) { arguments in
            let args = try ToolArguments(arguments)
            let query = try args.requiredString("query")
            let limit = min(max(args.int("max_results") ?? 6, 1), 10)
            let results = try await search(query: query, limit: limit, session: session)
            if results.isEmpty { return "No results found for \"\(query)\"." }
            return results.enumerated().map { index, r in
                "\(index + 1). \(r.title)\n   \(r.url)\n   \(r.snippet)"
            }.joined(separator: "\n\n")
        }
    }

    static let desktopUserAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"

    /// DuckDuckGo's no-JS endpoints. POST is used: GET requests are frequently answered with a bot challenge.
    static func search(query: String, limit: Int, session: URLSession) async throws -> [SearchResult] {
        var sawChallenge = false
        for endpoint in ["https://html.duckduckgo.com/html/", "https://lite.duckduckgo.com/lite/"] {
            var request = URLRequest(url: URL(string: endpoint)!)
            request.httpMethod = "POST"
            var form = URLComponents()
            form.queryItems = [URLQueryItem(name: "q", value: query)]
            request.httpBody = Data((form.percentEncodedQuery ?? "").replacingOccurrences(of: "+", with: "%2B").utf8)
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            request.setValue(desktopUserAgent, forHTTPHeaderField: "User-Agent")
            request.setValue("text/html", forHTTPHeaderField: "Accept")
            request.setValue(Locale.preferredLanguages.first ?? "en-US", forHTTPHeaderField: "Accept-Language")
            request.timeoutInterval = 20
            guard let (data, response) = try? await session.data(for: request) else { continue }
            let html = String(decoding: data, as: UTF8.self)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if status == 202 || html.contains("anomaly-modal") || html.contains("anomaly.js") {
                sawChallenge = true
                continue
            }
            guard (200..<300).contains(status) else { continue }
            let results = endpoint.contains("lite") ? parseDuckDuckGoLite(html: html, limit: limit)
                                                    : parseDuckDuckGo(html: html, limit: limit)
            if !results.isEmpty { return results }
            if html.contains("No results") || html.contains("No more results") { return [] }
        }
        if sawChallenge { throw ToolError("Web search is temporarily rate limited. Try again shortly or fetch a known URL with web_fetch.") }
        return []
    }

    private static let ddgLiteLinkRegex = try! NSRegularExpression(
        pattern: #"<a[^>]*href="([^"]+)"[^>]*class='result-link'[^>]*>(.*?)</a>"#,
        options: [.dotMatchesLineSeparators, .caseInsensitive]
    )
    private static let ddgLiteSnippetRegex = try! NSRegularExpression(
        pattern: #"<td class='result-snippet'>(.*?)</td>"#,
        options: [.dotMatchesLineSeparators, .caseInsensitive]
    )
    private static let ddgAnchorRegex = try! NSRegularExpression(
        pattern: #"<a[^>]*class="result__a"[^>]*href="([^"]+)"[^>]*>(.*?)</a>"#,
        options: [.dotMatchesLineSeparators, .caseInsensitive]
    )
    private static let ddgSnippetRegex = try! NSRegularExpression(
        pattern: #"class="result__snippet"[^>]*>(.*?)</(?:a|div|td)>"#,
        options: [.dotMatchesLineSeparators, .caseInsensitive]
    )

    /// Parses DuckDuckGo Lite's table layout.
    static func parseDuckDuckGoLite(html: String, limit: Int) -> [SearchResult] {
        let range = NSRange(html.startIndex..., in: html)
        let links = ddgLiteLinkRegex.matches(in: html, range: range)
        let snippets = ddgLiteSnippetRegex.matches(in: html, range: range)
        func group(_ m: NSTextCheckingResult, _ i: Int) -> String {
            Range(m.range(at: i), in: html).map { String(html[$0]) } ?? ""
        }
        var results: [SearchResult] = []
        for match in links {
            guard let url = resolveDuckDuckGoLink(HTMLText.decodeEntities(group(match, 1))),
                  !url.contains("duckduckgo.com/y.js") else { continue }
            // Each snippet row follows its link row.
            let text = snippets.first { $0.range.location > match.range.location }
                .map { HTMLText.plain(fromFragment: group($0, 1)) } ?? ""
            results.append(SearchResult(title: HTMLText.plain(fromFragment: group(match, 2)), url: url, snippet: text))
            if results.count >= limit { break }
        }
        return results
    }

    /// Parses DuckDuckGo's HTML results page.
    static func parseDuckDuckGo(html: String, limit: Int) -> [SearchResult] {
        let blocks = html.components(separatedBy: "class=\"result__body")
        var results: [SearchResult] = []
        for block in blocks.dropFirst() {
            guard let anchor = firstMatch(ddgAnchorRegex, in: block),
                  anchor.count == 3 else { continue }
            let href = HTMLText.decodeEntities(anchor[1])
            let title = HTMLText.plain(fromFragment: anchor[2])
            let snippet = firstMatch(ddgSnippetRegex, in: block)
                .map { HTMLText.plain(fromFragment: $0[1]) } ?? ""
            guard let url = resolveDuckDuckGoLink(href), !url.contains("duckduckgo.com/y.js") else { continue }
            results.append(SearchResult(title: title, url: url, snippet: snippet))
            if results.count >= limit { break }
        }
        return results
    }

    static func resolveDuckDuckGoLink(_ href: String) -> String? {
        var link = href
        if link.hasPrefix("//") { link = "https:" + link }
        guard let components = URLComponents(string: link) else { return nil }
        if components.host?.hasSuffix("duckduckgo.com") == true,
           let target = components.queryItems?.first(where: { $0.name == "uddg" })?.value {
            return target
        }
        return link.hasPrefix("http") ? link : nil
    }

    // MARK: web_fetch

    static func webFetch(session: URLSession = .shared) -> PiNativeTool {
        PiNativeTool(
            name: "web_fetch",
            description: "Fetch a web page (http/https) and return its readable text content, title first, plus the page's main images (URLs you can show with markdown).",
            parameters: """
            {"type":"object","properties":{
              "url":{"type":"string","description":"Absolute http(s) URL"},
              "max_characters":{"type":"integer","description":"Maximum characters of text to return (default 12000)"}
            },"required":["url"]}
            """
        ) { arguments in
            let args = try ToolArguments(arguments)
            let raw = try args.requiredString("url")
            guard let url = URL(string: raw), let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme)
            else { throw ToolError("Invalid URL: \(raw)") }
            let limit = min(max(args.int("max_characters") ?? 12_000, 500), 40_000)
            var request = URLRequest(url: url)
            request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
            request.timeoutInterval = 25
            let (data, response) = try await session.data(for: request)
            let http = response as? HTTPURLResponse
            if let http, !(200..<400).contains(http.statusCode) {
                throw ToolError("HTTP \(http.statusCode) fetching \(url.absoluteString)")
            }
            let mime = http?.mimeType?.lowercased() ?? ""
            let encoding = http?.textEncodingName.flatMap(String.Encoding.init(ianaName:)) ?? .utf8
            let text = String(data: data, encoding: encoding) ?? String(decoding: data, as: UTF8.self)
            let finalURL = response.url?.absoluteString ?? url.absoluteString
            if mime.contains("html") || text.range(of: "<html", options: .caseInsensitive) != nil {
                let page = HTMLText.readable(fromDocument: text)
                let body = HTMLText.truncate(page.text, limit: limit)
                let images = HTMLText.images(inDocument: text, baseURL: response.url ?? url)
                let imageList = images.isEmpty ? "" : "\nImages:\n" + images.map { "- \($0.alt.isEmpty ? "image" : $0.alt): \($0.url)" }.joined(separator: "\n")
                return "URL: \(finalURL)\nTitle: \(page.title)\(imageList)\n\n\(body)"
            }
            if mime.hasPrefix("text/") || mime.contains("json") || mime.contains("xml") || mime.isEmpty {
                return "URL: \(finalURL)\n\n\(HTMLText.truncate(text, limit: limit))"
            }
            return "URL: \(finalURL)\nThe resource is \(mime) (\(data.count) bytes) and has no readable text."
        }
    }

    // MARK: image_search

    struct ImageResult: Equatable, Sendable {
        var title: String
        var imageURL: String
        var pageURL: String
        var description: String
        var credit: String
    }

    static func imageSearch(session: URLSession = .shared) -> PiNativeTool {
        PiNativeTool(
            name: "image_search",
            description: """
            Find freely licensed photos and pictures (Wikimedia Commons) of things, places, animals, people, \
            artworks and events. Returns direct image URLs. To show one, put ![short description](image URL) \
            on its own line in your reply.
            """,
            parameters: """
            {"type":"object","properties":{
              "query":{"type":"string","description":"What to find a picture of, in a few words"},
              "max_results":{"type":"integer","description":"Number of images (1-8, default 4)"}
            },"required":["query"]}
            """
        ) { arguments in
            let args = try ToolArguments(arguments)
            let query = try args.requiredString("query")
            let limit = min(max(args.int("max_results") ?? 4, 1), 8)
            let results = try await searchImages(query: query, limit: limit, session: session)
            if results.isEmpty { return "No pictures found for \"\(query)\". Try a simpler or more general query." }
            return results.enumerated().map { index, r in
                var line = "\(index + 1). \(r.title)\n   image: \(r.imageURL)"
                if !r.description.isEmpty { line += "\n   about: \(r.description)" }
                if !r.credit.isEmpty { line += "\n   credit: \(r.credit)" }
                return line
            }.joined(separator: "\n\n")
        }
    }

    static func searchImages(query: String, limit: Int, session: URLSession) async throws -> [ImageResult] {
        var components = URLComponents(string: "https://commons.wikimedia.org/w/api.php")!
        components.queryItems = [
            .init(name: "action", value: "query"), .init(name: "format", value: "json"), .init(name: "formatversion", value: "2"),
            .init(name: "generator", value: "search"), .init(name: "gsrsearch", value: "\(query) filetype:bitmap"),
            .init(name: "gsrnamespace", value: "6"), .init(name: "gsrlimit", value: String(limit * 2)),
            .init(name: "prop", value: "imageinfo"), .init(name: "iiprop", value: "url|size|mime|extmetadata"),
            .init(name: "iiurlwidth", value: "1280"),
            .init(name: "iiextmetadatafilter", value: "ImageDescription|Artist|LicenseShortName"),
        ]
        var request = URLRequest(url: components.url!)
        request.setValue("Jarvis/1.0 (open-source iOS voice assistant)", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 20
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw ToolError("Image search is unavailable right now.") }
        struct Reply: Decodable {
            struct Query: Decodable { var pages: [Page]? }
            struct Page: Decodable {
                var title: String
                var index: Int?
                var imageinfo: [Info]?
            }
            struct Info: Decodable {
                var url: String
                var thumburl: String?
                var descriptionurl: String?
                var mime: String?
                var width: Int?
                var extmetadata: [String: Meta]?
            }
            struct Meta: Decodable { var value: String? }
            var query: Query?
        }
        let reply = try JSONDecoder().decode(Reply.self, from: data)
        let pages = (reply.query?.pages ?? []).sorted { ($0.index ?? 0) < ($1.index ?? 0) }
        var results: [ImageResult] = []
        for page in pages {
            guard let info = page.imageinfo?.first, let mime = info.mime, ["image/jpeg", "image/png", "image/webp", "image/gif"].contains(mime)
            else { continue }
            let meta = info.extmetadata ?? [:]
            let description = HTMLText.plain(fromFragment: meta["ImageDescription"]?.value ?? "")
            let artist = HTMLText.plain(fromFragment: meta["Artist"]?.value ?? "")
            let license = meta["LicenseShortName"]?.value ?? ""
            var title = page.title.replacingOccurrences(of: "File:", with: "")
            if let dot = title.lastIndex(of: ".") { title = String(title[..<dot]) }
            results.append(ImageResult(
                title: title,
                imageURL: info.thumburl ?? info.url,
                pageURL: info.descriptionurl ?? "",
                description: String(description.prefix(200)),
                credit: [artist.isEmpty ? nil : String(artist.prefix(80)), license.isEmpty ? nil : license]
                    .compactMap { $0 }.joined(separator: ", ")))
            if results.count == limit { break }
        }
        return results
    }

    // MARK: create_html_file

    static func createHTMLFile() -> PiNativeTool {
        PiNativeTool(
            name: "create_html_file",
            description: """
            Create an HTML document the user can open full screen, scroll, print and share: formatted reports, \
            itineraries, comparison tables, charts (inline SVG, or a chart library from a CDN), recipes, \
            checklists, small interactive tools. Pass one complete, self-contained HTML document with inline CSS \
            that looks good on a phone and in dark mode (prefers-color-scheme). It appears as a card under your \
            reply; don't paste the HTML into your reply, just say in a sentence what you made.
            """,
            parameters: """
            {"type":"object","properties":{
              "title":{"type":"string","description":"Short title shown on the card"},
              "html":{"type":"string","description":"The complete HTML document"}
            },"required":["title","html"]}
            """
        ) { arguments in
            let args = try ToolArguments(arguments)
            let title = try args.requiredString("title")
            let html = try args.requiredString("html")
            guard html.count < 2_000_000 else { throw ToolError("That document is too large (over 2 MB).") }
            let file = try GeneratedFiles.saveHTML(title: title, html: html)
            return "[file:\(file.id)] Created \"\(file.title)\". The user sees it as a card under your reply and can open it."
        }
    }

    // MARK: current_datetime

    static func currentDateTime(now: @escaping @Sendable () -> Date = Date.init) -> PiNativeTool {
        PiNativeTool(
            name: "current_datetime",
            description: "Get the user's current local date, time, weekday and time zone.",
            parameters: #"{"type":"object","properties":{}}"#
        ) { _ in
            let date = now()
            let zone = TimeZone.current
            let full = DateFormatter()
            full.locale = Locale.current
            full.timeZone = zone
            full.dateStyle = .full
            full.timeStyle = .long
            let iso = ISO8601DateFormatter()
            iso.timeZone = zone
            iso.formatOptions = [.withInternetDateTime]
            let offset = zone.secondsFromGMT(for: date)
            let sign = offset >= 0 ? "+" : "-"
            let hours = abs(offset) / 3600, minutes = (abs(offset) % 3600) / 60
            return """
            Local: \(full.string(from: date))
            ISO 8601: \(iso.string(from: date))
            Time zone: \(zone.identifier) (UTC\(sign)\(String(format: "%02d:%02d", hours, minutes)))
            Locale: \(Locale.current.identifier)
            """
        }
    }

    // MARK: helpers

    static func firstMatch(_ regex: NSRegularExpression, in text: String) -> [String]? {
        guard let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
        return (0..<match.numberOfRanges).map { i in
            Range(match.range(at: i), in: text).map { String(text[$0]) } ?? ""
        }
    }

    static func firstMatch(_ pattern: String, in text: String) -> [String]? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators, .caseInsensitive]) else { return nil }
        return firstMatch(regex, in: text)
    }
}

struct ToolError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// Typed access to a tool's JSON arguments.
struct ToolArguments {
    let values: [String: Any]

    init(_ json: String) throws {
        let object = try JSONSerialization.jsonObject(with: Data(json.utf8), options: [.fragmentsAllowed])
        values = object as? [String: Any] ?? [:]
    }

    func string(_ key: String) -> String? {
        (values[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func requiredString(_ key: String) throws -> String {
        guard let value = string(key), !value.isEmpty else { throw ToolError("Missing required argument \"\(key)\"") }
        return value
    }

    func int(_ key: String) -> Int? {
        if let n = values[key] as? NSNumber { return n.intValue }
        if let s = values[key] as? String { return Int(s) }
        return nil
    }

    func bool(_ key: String) -> Bool? {
        if let b = values[key] as? Bool { return b }
        if let s = values[key] as? String { return ["true", "yes", "1"].contains(s.lowercased()) }
        return nil
    }
}

extension String.Encoding {
    init?(ianaName: String) {
        let cf = CFStringConvertIANACharSetNameToEncoding(ianaName as CFString)
        guard cf != kCFStringEncodingInvalidId else { return nil }
        self.init(rawValue: CFStringConvertEncodingToNSStringEncoding(cf))
    }
}

/// Lightweight HTML → readable text (no WebKit, safe off the main thread).
enum HTMLText {
    struct Page {
        var title: String
        var text: String
    }

    private static let titleRegex = try! NSRegularExpression(pattern: #"<title[^>]*>(.*?)</title>"#, options: [.dotMatchesLineSeparators, .caseInsensitive])
    private static let mainRegex = try! NSRegularExpression(pattern: #"<(main|article)\b[^>]*>(.*)</\1>"#, options: [.dotMatchesLineSeparators, .caseInsensitive])
    private static let bodyRegex = try! NSRegularExpression(pattern: #"<body\b[^>]*>(.*)</body>"#, options: [.dotMatchesLineSeparators, .caseInsensitive])
    private static let commentRegex = try! NSRegularExpression(pattern: #"<!--.*?-->"#, options: [.dotMatchesLineSeparators])
    private static let chromeTagRegex = try! NSRegularExpression(
        pattern: #"<(script|style|noscript|svg|template|iframe|canvas|form|nav|footer|header|aside)\b[^>]*>.*?</\1>"#,
        options: [.dotMatchesLineSeparators, .caseInsensitive]
    )
    private static let listItemRegex = try! NSRegularExpression(pattern: #"<li\b[^>]*>"#, options: [.caseInsensitive])
    private static let breakRegex = try! NSRegularExpression(pattern: #"<(br|hr)\b[^>]*>"#, options: [.caseInsensitive])
    private static let blockTagRegex = try! NSRegularExpression(
        pattern: #"</?(p|div|section|article|h[1-6]|tr|table|ul|ol|blockquote|pre|dl|dt|dd)\b[^>]*>"#,
        options: [.caseInsensitive]
    )
    private static let anyTagRegex = try! NSRegularExpression(pattern: #"<[^>]+>"#)
    // ICU syntax: `\x{00a0}`, not Swift's `\u{00a0}` (that pattern fails to compile and `try!` traps).
    private static let horizontalSpaceRegex = try! NSRegularExpression(pattern: #"[ \t\x{00a0}]+"#)
    private static let whitespaceRegex = try! NSRegularExpression(pattern: #"\s+"#)
    private static let entityRegex = try! NSRegularExpression(pattern: "&(#x?[0-9a-fA-F]+|[a-zA-Z]+);")

    private static func replacing(_ regex: NSRegularExpression, in text: String, with template: String) -> String {
        regex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: template)
    }

    private static let ogImageRegex = try! NSRegularExpression(
        pattern: #"<meta[^>]+(?:property|name)=["'](?:og:image|twitter:image)(?::src)?["'][^>]*>"#, options: [.caseInsensitive])
    private static let contentAttrRegex = try! NSRegularExpression(pattern: #"content=["']([^"']+)["']"#, options: [.caseInsensitive])
    private static let imgTagRegex = try! NSRegularExpression(pattern: #"<img\b[^>]*>"#, options: [.caseInsensitive])
    private static let srcAttrRegex = try! NSRegularExpression(pattern: #"\s(?:data-src|src)=["']([^"']+)["']"#, options: [.caseInsensitive])
    private static let altAttrRegex = try! NSRegularExpression(pattern: #"\salt=["']([^"']*)["']"#, options: [.caseInsensitive])
    private static let sizeAttrRegex = try! NSRegularExpression(pattern: #"\s(?:width|height)=["']?(\d+)"#, options: [.caseInsensitive])

    /// The page's lead image (og:image) and its main content images, as absolute URLs (at most `limit`).
    static func images(inDocument html: String, baseURL: URL, limit: Int = 6) -> [(alt: String, url: String)] {
        var found: [(alt: String, url: String)] = []
        var seen = Set<String>()
        func add(_ raw: String, alt: String) {
            let decoded = decodeEntities(raw)
            guard let url = URL(string: decoded, relativeTo: baseURL)?.absoluteURL,
                  let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme) else { return }
            let lower = url.absoluteString.lowercased()
            let path = url.path().lowercased()
            if path.hasSuffix(".svg") || path.hasSuffix(".ico") { return }
            for junk in ["logo", "icon", "avatar", "sprite", "pixel", "spacer", "badge", "tracking", "1x1", "blank."] where lower.contains(junk) { return }
            guard seen.insert(url.absoluteString).inserted else { return }
            found.append((alt: plain(fromFragment: alt), url: url.absoluteString))
        }
        let full = NSRange(html.startIndex..., in: html)
        if let meta = ogImageRegex.firstMatch(in: html, range: full), let tag = Range(meta.range, in: html),
           let content = NativeTools.firstMatch(contentAttrRegex, in: String(html[tag]))?[1] {
            add(content, alt: NativeTools.firstMatch(titleRegex, in: html)?[1] ?? "")
        }
        var body = html
        if let main = NativeTools.firstMatch(mainRegex, in: html), main.count == 3 { body = main[2] }
        else if let b = NativeTools.firstMatch(bodyRegex, in: html) { body = b[1] }
        for match in imgTagRegex.matches(in: body, range: NSRange(body.startIndex..., in: body)) {
            guard found.count < limit, let range = Range(match.range, in: body) else { break }
            let tag = String(body[range])
            guard let src = NativeTools.firstMatch(srcAttrRegex, in: tag)?[1], !src.hasPrefix("data:") else { continue }
            // Skip tiny images (icons, trackers) when the size is declared.
            let sizes = sizeAttrRegex.matches(in: tag, range: NSRange(tag.startIndex..., in: tag))
                .compactMap { Range($0.range(at: 1), in: tag).flatMap { Int(tag[$0]) } }
            if let smallest = sizes.min(), smallest < 120 { continue }
            add(src, alt: NativeTools.firstMatch(altAttrRegex, in: tag)?[1] ?? "")
        }
        return Array(found.prefix(limit))
    }

    static func readable(fromDocument html: String) -> Page {
        let title = NativeTools.firstMatch(titleRegex, in: html).map { plain(fromFragment: $0[1]) } ?? ""
        var body = html
        // Prefer <main>/<article> when present.
        if let main = NativeTools.firstMatch(mainRegex, in: body), main.count == 3,
           main[2].count > 500 {
            body = main[2]
        } else if let b = NativeTools.firstMatch(bodyRegex, in: body) {
            body = b[1]
        }
        return Page(title: title, text: plain(fromFragment: body, keepBlocks: true))
    }

    static func plain(fromFragment html: String, keepBlocks: Bool = false) -> String {
        var s = html
        if s.contains("<!--") { s = replacing(commentRegex, in: s, with: " ") }
        if s.contains("<") {
            s = replacing(chromeTagRegex, in: s, with: " ")
            if keepBlocks {
                s = replacing(listItemRegex, in: s, with: "\n• ")
                s = replacing(breakRegex, in: s, with: "\n")
                s = replacing(blockTagRegex, in: s, with: "\n")
            }
            s = replacing(anyTagRegex, in: s, with: " ")
        }
        s = decodeEntities(s)
        if keepBlocks {
            let lines = s.components(separatedBy: .newlines)
                .map { replacing(horizontalSpaceRegex, in: $0, with: " ").trimmingCharacters(in: .whitespaces) }
            var out: [String] = []
            for line in lines {
                if line.isEmpty {
                    if out.last?.isEmpty == false { out.append("") }
                } else {
                    out.append(line)
                }
            }
            return out.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return replacing(whitespaceRegex, in: s, with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static let namedEntities: [String: String] = [
        "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "#39": "'", "nbsp": " ",
        "ndash": "–", "mdash": "—", "hellip": "…", "rsquo": "’", "lsquo": "‘", "rdquo": "”", "ldquo": "“",
        "copy": "©", "reg": "®", "trade": "™", "middot": "·", "bull": "•", "euro": "€", "pound": "£", "deg": "°",
    ]

    static func decodeEntities(_ text: String) -> String {
        guard text.contains("&") else { return text }
        let ns = text as NSString
        var result = ""
        result.reserveCapacity(text.count)
        var last = 0
        for match in entityRegex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            result += ns.substring(with: NSRange(location: last, length: match.range.location - last))
            let name = ns.substring(with: match.range(at: 1))
            var replacement: String?
            if name.hasPrefix("#x") || name.hasPrefix("#X") {
                replacement = UInt32(name.dropFirst(2), radix: 16).flatMap(Unicode.Scalar.init).map { String(Character($0)) }
            } else if name.hasPrefix("#") {
                replacement = UInt32(name.dropFirst()).flatMap(Unicode.Scalar.init).map { String(Character($0)) }
            } else {
                replacement = namedEntities[name.lowercased()]
            }
            result += replacement ?? ns.substring(with: match.range)
            last = match.range.location + match.range.length
        }
        result += ns.substring(from: last)
        return result
    }

    static func truncate(_ text: String, limit: Int) -> String {
        guard text.count > limit else { return text }
        return String(text.prefix(limit)) + "\n…[truncated \(text.count - limit) characters]"
    }
}
