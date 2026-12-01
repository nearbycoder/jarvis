import SwiftUI
import UIKit

// MARK: - Rendering

/// Renders an assistant reply: plain text fast path, otherwise markdown blocks.
struct RichText: View {
    var text: String

    var body: some View {
        if Markdown.needsBlocks(text) {
            let blocks = Markdown.blocks(text)
            VStack(alignment: .leading, spacing: 10) {
                ForEach(blocks.enumerated(), id: \.offset) { _, block in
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
                ForEach(rows.enumerated(), id: \.offset) { _, row in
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
