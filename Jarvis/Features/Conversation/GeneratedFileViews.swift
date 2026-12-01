import SwiftUI
import WebKit

/// A document the assistant made, shown under its reply. Tap to open it full screen.
struct GeneratedFileCard: View {
    var fileID: String
    var tint: Color
    @State private var open = false

    var body: some View {
        if let file = GeneratedFiles.file(id: fileID) {
            Button { open = true } label: {
                HStack(spacing: 12) {
                    Image(systemName: "doc.richtext.fill")
                        .font(.title3)
                        .foregroundStyle(tint)
                        .frame(width: 40, height: 40)
                        .background(tint.opacity(0.15), in: .rect(cornerRadius: 10, style: .continuous))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(file.title).font(.subheadline.weight(.semibold)).lineLimit(2)
                        Text("HTML document · Tap to open").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right").font(.caption.weight(.bold)).foregroundStyle(.tertiary)
                }
                .padding(10)
                .frame(maxWidth: 360, alignment: .leading)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 16, style: .continuous))
            .accessibilityHint("Opens the document")
            .sheet(isPresented: $open) {
                HTMLViewerSheet(source: .file(file))
            }
        }
    }
}

struct HTMLViewerSheet: View {
    enum Source {
        case file(GeneratedFiles.File)
        case html(String, title: String)

        var title: String {
            switch self {
            case .file(let file): file.title
            case .html(_, let title): title
            }
        }
    }

    var source: Source
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            HTMLWebView(source: source)
                .ignoresSafeArea(edges: .bottom)
                .navigationTitle(source.title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Done", systemImage: "xmark") { dismiss() }
                    }
                    if case .file(let file) = source {
                        ToolbarItem(placement: .primaryAction) {
                            ShareLink(item: file.url, preview: SharePreview(file.title))
                        }
                    }
                }
        }
    }
}

/// Shows generated HTML. Scripts run (charts, small tools); links open in the browser.
private struct HTMLWebView: UIViewRepresentable {
    var source: HTMLViewerSheet.Source

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        let view = WKWebView(frame: .zero, configuration: config)
        view.navigationDelegate = context.coordinator
        view.isOpaque = false
        view.backgroundColor = .systemBackground
        switch source {
        case .file(let file):
            view.loadFileURL(file.url, allowingReadAccessTo: file.url)
        case .html(let html, let title):
            view.loadHTMLString(GeneratedFiles.normalizedHTML(html, title: title), baseURL: nil)
        }
        return view
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKNavigationDelegate {
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            // The document itself (and in-page anchors) load here; tapped links go to Safari.
            guard action.navigationType == .linkActivated, let url = action.request.url,
                  let scheme = url.scheme?.lowercased(), ["http", "https", "mailto", "tel"].contains(scheme) else { return .allow }
            await UIApplication.shared.open(url)
            return .cancel
        }
    }
}
