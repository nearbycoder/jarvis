import SwiftUI
import UIKit

// MARK: - Parsing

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

enum Markdown {
    /// Quick check so plain spoken replies skip block parsing.
    static func needsBlocks(_ text: String) -> Bool {
        text.contains("\n") || text.contains("![") || text.hasPrefix("#") || text.hasPrefix("- ") || text.hasPrefix("* ")
            || text.hasPrefix("|") || text.hasPrefix("```") || text.hasPrefix(">")
    }

    static func blocks(_ text: String) -> [MarkdownBlock] {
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
            if let heading = trimmed.wholeMatch(of: /(#{1,6})\s+(.+?)\s*#*/) {
                flushAll()
                blocks.append(.heading(level: heading.output.1.count, text: String(heading.output.2)))
                i += 1
                continue
            }
            if trimmed.count >= 3, trimmed.allSatisfy({ $0 == "-" || $0 == "*" || $0 == "_" || $0 == " " }),
               Set(trimmed.filter { $0 != " " }).count == 1 {
                flushAll()
                blocks.append(.rule)
                i += 1
                continue
            }
            if let item = line.wholeMatch(of: /(\s*)([-*+•]|\d{1,3}[.)])\s+(.*)/) {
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

    /// Adds a text block, pulling any `![alt](url)` images out into their own blocks after it.
    private static func appendText(_ text: String, into blocks: inout [MarkdownBlock], make: (String) -> MarkdownBlock) {
        let images = text.matches(of: /!\[([^\]]*)\]\(\s*<?([^)\s>]+)>?(?:\s+"[^"]*")?\s*\)/)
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

    /// Inline markdown (bold, italics, code, links); falls back to the raw text.
    static func inline(_ text: String) -> AttributedString {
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

// MARK: - Rendering

/// Renders an assistant reply: plain text fast path, otherwise markdown blocks.
struct RichText: View {
    var text: String

    var body: some View {
        if Markdown.needsBlocks(text) {
            let blocks = Markdown.blocks(text)
            VStack(alignment: .leading, spacing: 10) {
                ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                    BlockView(block: block)
                }
            }
        } else {
            Text(Markdown.inline(text))
        }
    }
}

private struct BlockView: View {
    var block: MarkdownBlock

    var body: some View {
        switch block {
        case .heading(let level, let text):
            Text(Markdown.inline(text))
                .font(level <= 1 ? .title3.weight(.bold) : level == 2 ? .headline : .subheadline.weight(.semibold))
                .padding(.top, 2)
        case .paragraph(let text):
            Text(Markdown.inline(text))
        case .listItem(let marker, let level, let text):
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(marker)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .frame(minWidth: marker == "•" ? 10 : 20, alignment: .trailing)
                Text(Markdown.inline(text))
            }
            .padding(.leading, CGFloat(level) * 16)
        case .quote(let text):
            Text(Markdown.inline(text))
                .foregroundStyle(.secondary)
                .padding(.leading, 12)
                .overlay(alignment: .leading) {
                    Capsule().fill(.tertiary).frame(width: 3)
                }
        case .code(let language, let code):
            CodeBlockView(language: language, code: code)
        case .table(let header, let rows):
            TableBlockView(header: header, rows: rows)
        case .image(let alt, let url):
            if let url = URL(string: url) {
                RemoteImageView(url: url, alt: alt)
            }
        case .rule:
            Divider()
        }
    }
}

private struct CodeBlockView: View {
    var language: String
    var code: String
    @State private var copied = false
    @State private var previewing = false

    private var isHTML: Bool { ["html", "htm", "svg", "xml"].contains(language) && code.contains("<") }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                Text(language.isEmpty ? "code" : language)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if isHTML {
                    Button("Preview", systemImage: "eye") { previewing = true }
                        .font(.caption.weight(.medium))
                }
                Button(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc") {
                    UIPasteboard.general.string = code
                    copied = true
                    Task { try? await Task.sleep(for: .seconds(1.5)); copied = false }
                }
                .font(.caption.weight(.medium))
            }
            .buttonStyle(.borderless)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            ScrollView(.horizontal, showsIndicators: false) {
                Text(code)
                    .font(.system(.footnote, design: .monospaced))
                    .textSelection(.enabled)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 10)
            }
        }
        .background(.fill.tertiary, in: .rect(cornerRadius: 12, style: .continuous))
        .sheet(isPresented: $previewing) {
            HTMLViewerSheet(source: .html(code, title: "Preview"))
        }
    }
}

private struct TableBlockView: View {
    var header: [String]
    var rows: [[String]]

    var body: some View {
        let columns = max(header.count, rows.map(\.count).max() ?? 0)
        ScrollView(.horizontal, showsIndicators: false) {
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 8) {
                GridRow {
                    ForEach(0..<columns, id: \.self) { c in
                        Text(Markdown.inline(c < header.count ? header[c] : ""))
                            .font(.subheadline.weight(.semibold))
                    }
                }
                Divider()
                ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                    GridRow {
                        ForEach(0..<columns, id: \.self) { c in
                            Text(Markdown.inline(c < row.count ? row[c] : ""))
                                .font(.subheadline)
                                .frame(maxWidth: 220, alignment: .leading)
                        }
                    }
                }
            }
            .padding(12)
        }
        .background(.fill.quaternary, in: .rect(cornerRadius: 12, style: .continuous))
    }
}

// MARK: - Images

/// Loads remote images with a browser user agent (some hosts refuse the default one) and caches them.
@MainActor
final class RemoteImageCache {
    static let shared = RemoteImageCache()
    private let cache = NSCache<NSURL, UIImage>()
    private let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.urlCache = URLCache(memoryCapacity: 16 << 20, diskCapacity: 128 << 20)
        config.requestCachePolicy = .returnCacheDataElseLoad
        config.httpAdditionalHeaders = ["User-Agent": NativeTools.userAgent, "Accept": "image/*"]
        return URLSession(configuration: config)
    }()

    func cached(_ url: URL) -> UIImage? { cache.object(forKey: url as NSURL) }

    func load(_ url: URL) async throws -> UIImage {
        if let hit = cached(url) { return hit }
        let (data, response) = try await session.data(from: url)
        guard (response as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) ?? true,
              let image = await Task.detached(operation: { UIImage(data: data)?.preparingForDisplay() }).value
        else { throw URLError(.cannotDecodeContentData) }
        cache.setObject(image, forKey: url as NSURL)
        return image
    }
}

struct RemoteImageView: View {
    var url: URL
    var alt: String
    @State private var image: UIImage?
    @State private var failed = false
    @State private var showViewer = false

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: .infinity, maxHeight: 340)
                    .clipShape(.rect(cornerRadius: 14, style: .continuous))
                    .onTapGesture { showViewer = true }
                    .accessibilityLabel(alt.isEmpty ? "Image" : alt)
                    .accessibilityAddTraits(.isImage)
            } else if failed {
                Label(alt.isEmpty ? "Image couldn't load" : alt, systemImage: "photo.badge.exclamationmark")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(.fill.tertiary)
                    .frame(height: 180)
                    .overlay { ProgressView() }
            }
        }
        .task(id: url) {
            if let hit = RemoteImageCache.shared.cached(url) { image = hit; return }
            do { image = try await RemoteImageCache.shared.load(url) } catch { failed = true }
        }
        .sheet(isPresented: $showViewer) {
            if let image { ImageViewerSheet(image: image, alt: alt, url: url) }
        }
    }
}

private struct ImageViewerSheet: View {
    var image: UIImage
    var alt: String
    var url: URL
    @Environment(\.dismiss) private var dismiss
    @State private var scale: CGFloat = 1

    var body: some View {
        NavigationStack {
            Image(uiImage: image)
                .resizable()
                .scaledToFit()
                .scaleEffect(scale)
                .gesture(MagnifyGesture().onChanged { scale = max(1, $0.magnification) }.onEnded { _ in
                    withAnimation(.smooth) { scale = 1 }
                })
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .navigationTitle(alt)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Done", systemImage: "xmark") { dismiss() }
                    }
                    ToolbarItem(placement: .primaryAction) {
                        ShareLink(item: Image(uiImage: image), preview: SharePreview(alt.isEmpty ? "Image" : alt, image: Image(uiImage: image)))
                    }
                }
        }
    }
}
