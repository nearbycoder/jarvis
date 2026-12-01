import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct ShareView: View {
    @Bindable var model: ShareModel
    var onCancel: () -> Void
    var onSend: () -> Void
    @FocusState private var noteFocused: Bool

    private var tint: Color {
        let name = model.assistants.first { $0.id == model.selectedID }?.tintName
        return (name.flatMap(AssistantTint.init(rawValue:)) ?? .blue).color
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    preview
                    if !model.assistants.isEmpty { assistantPicker }
                    request
                    if let error = model.error {
                        Label(error, systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote)
                            .foregroundStyle(.orange)
                    }
                }
                .padding(20)
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("Send to Jarvis")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", systemImage: "xmark", action: onCancel)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Send", systemImage: model.sent ? "checkmark" : "arrow.up", action: onSend)
                        .buttonStyle(.glassProminent)
                        .tint(tint)
                        .disabled(!model.hasContent || model.isLoading || model.sent)
                }
            }
        }
        .tint(tint)
    }

    private var preview: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: model.text.isEmpty ? "link" : "doc.richtext")
                .font(.title2)
                .foregroundStyle(tint)
                .frame(width: 44, height: 44)
                .glassEffect(.regular.tint(tint.opacity(0.25)), in: .rect(cornerRadius: 12, style: .continuous))
            VStack(alignment: .leading, spacing: 4) {
                if model.isLoading {
                    ProgressView()
                } else {
                    Text(model.title.isEmpty ? (URL(string: model.url)?.host() ?? "Shared text") : model.title)
                        .font(.headline)
                        .lineLimit(3)
                    if let host = URL(string: model.url)?.host() {
                        Text(host).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                    }
                    if !model.text.isEmpty {
                        Text(summaryLine)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .glassEffect(.regular, in: .rect(cornerRadius: 20, style: .continuous))
    }

    private var summaryLine: String {
        let words = model.text.split(whereSeparator: \.isWhitespace).count
        var line = "\(words.formatted()) words captured"
        if !model.selection.isEmpty { line += " · highlight included" }
        return line
    }

    private var assistantPicker: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Assistant").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(model.assistants) { assistant in
                        let selected = assistant.id == model.selectedID
                        let color = (AssistantTint(rawValue: assistant.tintName) ?? .blue).color
                        Button {
                            model.selectedID = assistant.id
                        } label: {
                            Label(assistant.name, systemImage: assistant.symbol)
                                .font(.subheadline.weight(selected ? .semibold : .regular))
                                .padding(.horizontal, 14)
                                .padding(.vertical, 9)
                                .foregroundStyle(selected ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
                        }
                        .buttonStyle(.plain)
                        .glassEffect(selected ? .regular.tint(color.opacity(0.8)).interactive() : .regular.interactive(),
                                     in: .capsule)
                        .accessibilityAddTraits(selected ? .isSelected : [])
                    }
                }
            }
            .scrollClipDisabled()
        }
    }

    private var request: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("What do you want to know?").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
            TextField(SharedArticle.defaultRequest, text: $model.note, axis: .vertical)
                .lineLimit(2...6)
                .focused($noteFocused)
                .padding(14)
                .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 18, style: .continuous))
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(["Summarize this for me.", "What are the key takeaways?", "Explain this simply.",
                             "Read this to me."], id: \.self) { suggestion in
                        Button(suggestion) { model.note = suggestion }
                            .font(.footnote)
                            .buttonStyle(.glass)
                    }
                }
            }
            .scrollClipDisabled()
        }
    }
}

@MainActor
@Observable
final class ShareModel {
    var assistants: [SharedAssistantSummary] = ShareInbox.assistants()
    var selectedID: UUID?
    var note = ""
    var url = ""
    var title = ""
    var text = ""
    var selection = ""
    var isLoading = true
    var error: String?
    var sent = false

    #if DEBUG
    static var sample: ShareModel {
        let model = ShareModel()
        model.url = "https://example.com/red-pandas"
        model.title = "Red pandas are thriving in a Nepal forest corridor"
        model.text = String(repeating: "word ", count: 1_240)
        model.selection = "Sightings doubled"
        model.isLoading = false
        return model
    }
    #endif

    init() {
        let last = ShareInbox.lastAssistantID
        selectedID = assistants.first { $0.id == last }?.id ?? assistants.first?.id
    }

    var hasContent: Bool { !url.isEmpty || !text.isEmpty }

    func makeArticle() -> SharedArticle? {
        guard hasContent else { return nil }
        return SharedArticle(assistantID: selectedID, url: url, title: title, text: text, selection: selection, note: note)
    }

    func load(from items: [NSExtensionItem]) async {
        defer { isLoading = false }
        for item in items {
            if title.isEmpty, let attributed = item.attributedContentText?.string, !attributed.isEmpty, attributed.count < 200 {
                title = attributed
            }
            for provider in item.attachments ?? [] {
                // Safari: the preprocessing script's results (url, title, selection, article text).
                if provider.hasItemConformingToTypeIdentifier(UTType.propertyList.identifier),
                   let dict = try? await provider.loadItem(forTypeIdentifier: UTType.propertyList.identifier) as? NSDictionary,
                   let results = dict[NSExtensionJavaScriptPreprocessingResultsKey] as? [String: Any] {
                    url = (results["url"] as? String) ?? url
                    title = (results["title"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? title
                    selection = (results["selection"] as? String) ?? ""
                    text = (results["text"] as? String) ?? text
                    continue
                }
                if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier),
                   let shared = try? await provider.loadItem(forTypeIdentifier: UTType.url.identifier) as? URL,
                   !shared.isFileURL {
                    if url.isEmpty { url = shared.absoluteString }
                    continue
                }
                if provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier),
                   let shared = try? await provider.loadItem(forTypeIdentifier: UTType.plainText.identifier) as? String {
                    let trimmed = shared.trimmingCharacters(in: .whitespacesAndNewlines)
                    if url.isEmpty, let link = Self.onlyLink(in: trimmed) {
                        url = link
                    } else if !trimmed.isEmpty, !text.contains(trimmed) {
                        text = text.isEmpty ? trimmed : text + "\n\n" + trimmed
                    }
                }
            }
        }
        if !hasContent { error = "There's nothing here Jarvis can read. Share a web page, link or text." }
    }

    /// The text is just a link (many apps share URLs as plain text).
    private static func onlyLink(in text: String) -> String? {
        guard !text.contains(" "), !text.contains("\n"),
              let url = URL(string: text), let scheme = url.scheme, ["http", "https"].contains(scheme.lowercased()) else { return nil }
        return text
    }
}
