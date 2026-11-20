import SwiftData
import SwiftUI

enum SidebarItem: Hashable {
    case assistant(UUID)
    case voices
    case settings
}

struct RootView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.modelContext) private var context
    @Environment(\.devicePosture) private var posture
    @Query(sort: \Assistant.sortOrder) private var assistants: [Assistant]
    @State private var selection: SidebarItem?
    @State private var compactColumn: NavigationSplitViewColumn = .detail
    @State private var columnVisibility: NavigationSplitViewVisibility = .automatic

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility, preferredCompactColumn: $compactColumn) {
            SidebarView(selection: $selection)
                .navigationSplitViewColumnWidth(min: 260, ideal: 300, max: 360)
        } detail: {
            NavigationStack {
                detail
            }
        }
        .onChange(of: assistants.map(\.id), initial: true) { _, ids in
            if selection == nil, let first = ids.first { selection = .assistant(first) }
        }
        .onChange(of: posture) { _, new in
            // Folding the Duo into tabletop: give the conversation the whole screen.
            if new.isSplit { columnVisibility = .detailOnly }
            else if new == .open { columnVisibility = .automatic }
        }
    }

    @ViewBuilder
    private var detail: some View {
        switch selection {
        case .assistant(let id):
            if let assistant = assistants.first(where: { $0.id == id }) {
                ConversationView(assistant: assistant)
                    .id(assistant.id)
            } else {
                placeholder
            }
        case .voices:
            VoiceLibraryView()
        case .settings:
            SettingsView()
        case nil:
            placeholder
        }
    }

    private var placeholder: some View {
        ContentUnavailableView("Choose an assistant", systemImage: "sparkles",
                               description: Text("Pick an assistant from the sidebar to start talking."))
    }
}

struct SidebarView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.modelContext) private var context
    @Query(sort: \Assistant.sortOrder) private var assistants: [Assistant]
    @Binding var selection: SidebarItem?
    @State private var editing: Assistant?
    @State private var creating: Assistant?

    var body: some View {
        List(selection: $selection) {
            Section("Assistants") {
                ForEach(assistants) { assistant in
                    NavigationLink(value: SidebarItem.assistant(assistant.id)) {
                        AssistantRow(assistant: assistant)
                    }
                    .contextMenu {
                        Button("Edit", systemImage: "slider.horizontal.3") { editing = assistant }
                        Button("Duplicate", systemImage: "plus.square.on.square") { duplicate(assistant) }
                        if assistants.count > 1 {
                            Button("Delete", systemImage: "trash", role: .destructive) { delete(assistant) }
                        }
                    }
                    .swipeActions {
                        if assistants.count > 1 {
                            Button("Delete", systemImage: "trash", role: .destructive) { delete(assistant) }
                        }
                        Button("Edit", systemImage: "slider.horizontal.3") { editing = assistant }.tint(.gray)
                    }
                }
                .onMove { from, to in
                    var ordered = assistants
                    ordered.move(fromOffsets: from, toOffset: to)
                    for (i, a) in ordered.enumerated() { a.sortOrder = i }
                }
                Button {
                    newAssistant()
                } label: {
                    Label("New Assistant", systemImage: "plus.circle.fill")
                }
                .keyboardShortcut("n", modifiers: .command)
            }
            Section("Library") {
                NavigationLink(value: SidebarItem.voices) {
                    Label("Voices", systemImage: "waveform")
                }
                NavigationLink(value: SidebarItem.settings) {
                    Label {
                        Text("Settings")
                    } icon: {
                        Image(systemName: "gearshape")
                    }
                    .badge(app.auth.isSignedIn ? nil : Text("Sign in"))
                }
                .keyboardShortcut(",", modifiers: .command)
            }
        }
        .navigationTitle("Jarvis")
        .sheet(item: $editing) { assistant in
            NavigationStack {
                AssistantEditorView(assistant: assistant, onDelete: assistants.count > 1 ? { delete(assistant) } : nil)
            }
        }
        .sheet(item: $creating) { assistant in
            NavigationStack { AssistantEditorView(assistant: assistant, isNew: true) }
        }
    }

    private func newAssistant() {
        let voice = try? context.fetch(FetchDescriptor<VoiceProfile>(predicate: #Predicate { $0.isPreset && $0.language == "en" })).first
        let assistant = Assistant(name: "New Assistant",
                                  systemPrompt: "You are a helpful, friendly assistant.",
                                  voiceID: voice?.id,
                                  tint: AssistantTint.allCases.randomElement() ?? .blue,
                                  sortOrder: (assistants.map(\.sortOrder).max() ?? 0) + 1)
        context.insert(assistant)
        try? context.save()
        selection = .assistant(assistant.id)
        creating = assistant
    }

    private func duplicate(_ source: Assistant) {
        let copy = Assistant(name: source.name + " Copy", systemPrompt: source.systemPrompt, greeting: source.greeting,
                             voiceID: source.voiceID, modelId: source.modelId, reasoningEffort: source.reasoningEffort,
                             symbol: source.symbol, tint: source.tint, sortOrder: source.sortOrder + 1)
        copy.mcpServerIDs = source.mcpServerIDs
        copy.nativeToolsEnabled = source.nativeToolsEnabled
        context.insert(copy)
        try? context.save()
    }

    private func delete(_ assistant: Assistant) {
        if selection == .assistant(assistant.id) {
            selection = assistants.first { $0.id != assistant.id }.map { .assistant($0.id) }
        }
        context.delete(assistant)
        try? context.save()
    }
}

struct AssistantRow: View {
    let assistant: Assistant
    var body: some View {
        HStack(spacing: 12) {
            AssistantAvatar(symbol: assistant.symbol, tint: assistant.tint.color, size: 38)
            VStack(alignment: .leading, spacing: 2) {
                Text(assistant.name).font(.body.weight(.semibold))
                Text(assistant.latestConversation?.orderedMessages.last?.text ?? assistant.greeting)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.vertical, 2)
    }
}
