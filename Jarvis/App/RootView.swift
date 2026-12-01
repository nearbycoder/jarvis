import SwiftData
import SwiftUI

enum SidebarItem: Hashable {
    case assistant(UUID)
    case schedules
    case voices
    case settings
}

struct RootView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.modelContext) private var context
    @Environment(\.devicePosture) private var posture
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Query(sort: \Assistant.sortOrder) private var assistants: [Assistant]
    @Query private var canvasApps: [CanvasApp]
    @State private var selection: SidebarItem?
    @State private var compactColumn: NavigationSplitViewColumn = .detail
    @State private var columnVisibility: NavigationSplitViewVisibility = .automatic

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility, preferredCompactColumn: $compactColumn) {
            SidebarView(selection: $selection)
                .safeAreaInset(edge: .bottom) {
                    if sizeClass == .compact { activeConversationBar }
                }
                .navigationSplitViewColumnWidth(min: 260, ideal: 300, max: 360)
        } detail: {
            NavigationStack {
                detail
            }
        }
        .onChange(of: assistants.map(\.id), initial: true) { _, ids in
            if let active = app.activeConversation, !ids.contains(active.assistant.id) {
                app.endConversation()
            }
            if case .assistant(let id) = selection, !ids.contains(id) { selection = nil }
            if let request = app.openConversationRequest, ids.contains(request.assistantID) {
                selection = .assistant(request.assistantID)
                compactColumn = .detail
                return
            }
            if selection == nil, let id = app.activeConversation?.assistant.id ?? ids.first {
                selection = .assistant(id)
            }
        }
        .onChange(of: selection, initial: true) { _, item in
            if case .assistant(let id) = item, let assistant = assistants.first(where: { $0.id == id }) {
                app.selectAssistant(assistant, context: context)
            }
        }
        .onChange(of: app.activeConversation?.assistant.id) { _, id in
            // Other windows showing a chat follow the assistant that owns the microphone.
            if let id, case .assistant = selection { selection = .assistant(id) }
        }
        .onChange(of: assistants.map { SharedAssistantSummary(id: $0.id, name: $0.name, symbol: $0.symbol, tintName: $0.tintName) },
                  initial: true) { _, summaries in
            // The share extension's assistant picker reads this.
            ShareInbox.publishAssistants(summaries)
        }
        .onChange(of: app.openAppRequest) { _, request in
            // Show the assistant that owns the app; its conversation opens it in the app panel.
            guard let request else { return }
            guard let target = canvasApps.first(where: { $0.shortID == request }),
                  let owner = target.ownerID, assistants.contains(where: { $0.id == owner }) else {
                app.openAppRequest = nil
                return
            }
            selection = .assistant(owner)
            compactColumn = .detail
        }
        .onChange(of: app.openConversationRequest, initial: true) { _, request in
            guard let request else { return }
            guard !assistants.isEmpty else { return }
            guard assistants.contains(where: { $0.id == request.assistantID }) else {
                app.openConversationRequest = nil
                return
            }
            selection = .assistant(request.assistantID)
            compactColumn = .detail
        }
        .onChange(of: app.pendingShares.first?.id, initial: true) { _, id in
            // Something was shared: open the assistant it was sent to; its conversation sends it.
            guard let id, let share = app.pendingShares.first,
                  let target = assistants.first(where: { $0.id == share.assistantID }) ?? assistants.first else { return }
            app.routeShare(id, to: target.id)
            selection = .assistant(target.id)
            compactColumn = .detail
        }
        .onChange(of: posture) { _, new in
            // Folding the Duo into tabletop: give the conversation the whole screen.
            if new.isSplit { columnVisibility = .detailOnly }
            else if new == .open { columnVisibility = .automatic }
        }
    }

    @ViewBuilder
    private var activeConversationBar: some View {
        VStack(spacing: 6) {
            if let unread = app.tasks.unreadCompletedTasks.first {
                BackgroundCompletionBar(task: unread) {
                    app.tasks.markRead(unread.id)
                    app.tasks.dismissFromBar(unread.id)
                    app.openConversationRequest = .init(
                        assistantID: unread.assistantID,
                        conversationID: unread.conversationID,
                        appShortID: unread.appIDs.last
                    )
                } onDismiss: {
                    app.tasks.dismissFromBar(unread.id)
                }
            }
            if let controller = app.activeConversation, controller.isBusy {
                ActiveConversationBar(controller: controller) {
                    selection = .assistant(controller.assistant.id)
                    compactColumn = .detail
                }
            }
        }
    }

    @ViewBuilder
    private var detail: some View {
        switch selection {
        case .assistant(let id):
            if let controller = app.activeConversation, controller.assistant.id == id {
                ConversationView(controller: controller)
                    .id(id)
                    .safeAreaInset(edge: .top) {
                        if let unread = app.tasks.unreadCompletedTasks.first(where: { $0.conversationID != controller.conversation.id }) {
                            BackgroundCompletionBar(task: unread) {
                                app.tasks.markRead(unread.id)
                                app.tasks.dismissFromBar(unread.id)
                                app.openConversationRequest = .init(
                                    assistantID: unread.assistantID,
                                    conversationID: unread.conversationID,
                                    appShortID: unread.appIDs.last
                                )
                            } onDismiss: {
                                app.tasks.dismissFromBar(unread.id)
                            }
                            .padding(.top, 4)
                            .transition(.move(edge: .top).combined(with: .opacity))
                        }
                    }
            }
        case .schedules:
            SchedulesView()
                .safeAreaInset(edge: .bottom) { activeConversationBar }
        case .voices:
            VoiceLibraryView()
                .safeAreaInset(edge: .bottom) { activeConversationBar }
        case .settings:
            SettingsView()
                .safeAreaInset(edge: .bottom) { activeConversationBar }
        case nil:
            placeholder
                .safeAreaInset(edge: .bottom) { activeConversationBar }
        }
    }

    private var placeholder: some View {
        ContentUnavailableView("Choose an assistant", systemImage: "sparkles",
                               description: Text("Pick an assistant from the sidebar to start talking."))
    }
}

private struct ActiveConversationBar: View {
    let controller: ConversationController
    let returnToChat: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            Button(action: returnToChat) {
                HStack(spacing: 10) {
                    AssistantAvatar(symbol: controller.assistant.symbol, tint: controller.assistant.tint.color, size: 32)
                    VStack(alignment: .leading) {
                        Text(controller.assistant.name).font(.subheadline.bold())
                        Text(controller.statusText).font(.caption).foregroundStyle(.secondary)
                    }
                }
                .padding(.leading, 12)
                .padding(.trailing, 16)
                .frame(minHeight: 48)
                .contentShape(.rect)
            }
            .accessibilityHint("Returns to the conversation")
            Button(action: controller.stopEverything) {
                Image(systemName: "stop.fill")
                    .frame(width: 44, height: 44)
                    .contentShape(.rect)
            }
            .accessibilityLabel("Stop conversation")
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .capsule)
        .padding([.horizontal, .bottom], 8)
    }
}

struct SidebarView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.modelContext) private var context
    @Query(sort: \Assistant.sortOrder) private var assistants: [Assistant]
    @Query private var schedules: [ScheduledTask]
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
                NavigationLink(value: SidebarItem.schedules) {
                    let activeSchedules = schedules.count { $0.enabled }
                    Label("Schedules", systemImage: "calendar.badge.clock")
                        .badge(activeSchedules > 0 ? activeSchedules : 0)
                }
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
        app.tasks.cancelAll(for: assistant.id)
        app.schedules.deleteSchedules(forAssistant: assistant.id, context: context)
        let next = assistants.first { $0.id != assistant.id }
        if selection == .assistant(assistant.id) {
            selection = next.map { .assistant($0.id) }
        }
        if app.activeConversation?.assistant.id == assistant.id { app.endConversation() }
        context.delete(assistant)
        try? context.save()
        // Its apps move to the next assistant rather than disappearing.
        CanvasApp.normalizeOwnership(in: context, fallback: next?.id)
    }
}

struct AssistantRow: View {
    @Environment(AppModel.self) private var app
    let assistant: Assistant
    var body: some View {
        let activeCount = app.tasks.activeTasks(for: assistant.id).count
        HStack(spacing: 12) {
            AssistantAvatar(symbol: assistant.symbol, tint: assistant.tint.color, size: 38)
            VStack(alignment: .leading, spacing: 2) {
                Text(assistant.name).font(.body.weight(.semibold))
                AssistantPreviewLine(assistant: assistant)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            if activeCount > 0 {
                Spacer(minLength: 4)
                HStack(spacing: 4) {
                    ProgressView().controlSize(.mini).tint(assistant.tint.color)
                    if activeCount > 1 {
                        Text("\(activeCount)")
                            .font(.caption2.weight(.semibold).monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .padding(.vertical, 2)
    }
}

/// The last thing said in an assistant's most recent conversation (its greeting when that
/// conversation is empty). Two one-row queries instead of loading every conversation and message.
private struct AssistantPreviewLine: View {
    let assistant: Assistant
    @Query private var latestConversation: [Conversation]

    init(assistant: Assistant) {
        self.assistant = assistant
        let assistantID = assistant.id
        var descriptor = FetchDescriptor<Conversation>(predicate: #Predicate { $0.assistant?.id == assistantID },
                                                       sortBy: [SortDescriptor(\.updatedAt, order: .reverse)])
        descriptor.fetchLimit = 1
        _latestConversation = Query(descriptor)
    }

    var body: some View {
        if let conversation = latestConversation.first {
            LatestMessageText(conversationID: conversation.id, fallback: assistant.greeting)
        } else {
            Text(assistant.greeting)
        }
    }
}
