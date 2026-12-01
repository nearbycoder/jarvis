import SwiftData
import SwiftUI

struct AssistantEditorView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @Bindable var assistant: Assistant
    var isNew = false
    var onDelete: (() -> Void)? = nil

    @Query(sort: \MCPServer.createdAt) private var servers: [MCPServer]
    @Query private var voices: [VoiceProfile]
    @Query(sort: \Skill.name) private var skills: [Skill]
    @Query private var schedules: [ScheduledTask]
    @State private var confirmDelete = false

    static let symbols = ["sparkles", "brain.head.profile", "magnifyingglass", "figure.run", "book.fill",
                          "graduationcap.fill", "fork.knife", "airplane", "briefcase.fill", "heart.fill",
                          "leaf.fill", "music.note", "paintbrush.fill", "chevron.left.forwardslash.chevron.right",
                          "globe.americas.fill", "house.fill", "dumbbell.fill", "theatermasks.fill", "moon.stars.fill", "bolt.fill"]

    private var selectedVoice: VoiceProfile? {
        voices.first { $0.id == assistant.voiceID }
    }

    var body: some View {
        Form {
            Section {
                VStack(spacing: 14) {
                    AssistantAvatar(symbol: assistant.symbol, tint: assistant.tint.color, size: 76)
                        .glassEffect(.regular.interactive(), in: .circle)
                    TextField("Name", text: $assistant.name)
                        .font(.title2.weight(.semibold))
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
                .listRowBackground(Color.clear)
            }

            Section("Appearance") {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 10) {
                        ForEach(AssistantTint.allCases) { tint in
                            Button {
                                assistant.tint = tint
                            } label: {
                                Circle().fill(tint.color).frame(width: 30, height: 30)
                                    .overlay {
                                        if assistant.tint == tint {
                                            Image(systemName: "checkmark").font(.caption.bold()).foregroundStyle(.white)
                                        }
                                    }
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(tint.rawValue.capitalized)
                        }
                    }
                    .padding(.vertical, 4)
                }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 44))], spacing: 10) {
                    ForEach(Self.symbols, id: \.self) { symbol in
                        Button {
                            assistant.symbol = symbol
                        } label: {
                            Image(systemName: symbol)
                                .font(.title3)
                                .frame(width: 44, height: 44)
                                .foregroundStyle(assistant.symbol == symbol ? .white : .primary)
                                .background(Circle().fill(assistant.symbol == symbol ? assistant.tint.color : .clear))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(symbol)
                    }
                }
                .padding(.vertical, 4)
            }

            Section {
                TextEditor(text: $assistant.systemPrompt)
                    .frame(minHeight: 160)
                    .font(.body)
            } header: {
                Text("Personality & instructions")
            } footer: {
                Text("This is the assistant's system prompt. Jarvis automatically adds voice-friendly speaking rules, the date and time.")
            }

            Section("Greeting") {
                TextField("Shown when a conversation starts", text: $assistant.greeting, axis: .vertical)
                    .lineLimit(1...3)
            }

            Section("Voice") {
                NavigationLink {
                    VoicePickerView(selection: $assistant.voiceID)
                } label: {
                    HStack {
                        Label("Voice", systemImage: "waveform")
                        Spacer()
                        if let voice = selectedVoice {
                            Text("\(voice.flag) \(voice.name)").foregroundStyle(.secondary)
                        } else {
                            Text("None").foregroundStyle(.secondary)
                        }
                    }
                }
                if let voice = selectedVoice {
                    Button("Preview Voice", systemImage: "play.circle") {
                        Task {
                            await app.previewVoice(VoiceLibraryView.sampleText(for: voice.language, name: assistant.name),
                                                     voice: voice.reverbVoice, language: voice.language)
                        }
                    }
                }
            }

            Section {
                Picker("Model", selection: $assistant.modelId) {
                    Text("Default (\(app.modelName(for: app.defaultModelId)))").tag("")
                    ForEach(app.availableModels) { model in
                        Text(model.name).tag(model.id)
                    }
                    if !assistant.modelId.isEmpty && !app.availableModels.contains(where: { $0.id == assistant.modelId }) {
                        Text(assistant.modelId).tag(assistant.modelId)
                    }
                }
                Picker("Reasoning", selection: $assistant.reasoningEffort) {
                    Text("Off").tag("off")
                    ForEach(ReasoningEffort.allCases) { effort in Text(effort.label).tag(effort.rawValue) }
                }
            } header: {
                Text("Brain")
            } footer: {
                Text("Runs through the Pi agent harness on your ChatGPT subscription. More reasoning is smarter but slower to answer.")
            }

            Section {
                NavigationLink {
                    MemoryView(assistant: assistant)
                } label: {
                    LabeledContent {
                        Text(assistant.memoryEnabled ? "\(assistant.memories.count)" : "Off")
                    } label: {
                        Label("Memory", systemImage: "brain")
                    }
                }
            } footer: {
                Text("\(assistant.name.isEmpty ? "This assistant" : assistant.name) remembers what you tell it across conversations.")
            }

            Section {
                ForEach(skills) { skill in
                    Toggle(isOn: skillBinding(skill)) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(skill.name).font(.body.monospaced())
                            Text(skill.summary).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        }
                    }
                }
                NavigationLink {
                    SkillsLibraryView()
                } label: {
                    Label(skills.isEmpty ? "Add Skills" : "Manage Skills", systemImage: "wand.and.stars")
                }
            } header: {
                Text("Skills")
            } footer: {
                Text("Saved procedures the assistant loads when a request matches. Say “make a skill that…” in a conversation to create one, or install from skills.sh.")
            }

            Section {
                NavigationLink {
                    SchedulesView(filterAssistant: assistant)
                } label: {
                    let count = schedules.count { $0.assistantID == assistant.id && $0.enabled }
                    LabeledContent {
                        Text("\(count)")
                    } label: {
                        Label("Scheduled Tasks", systemImage: "calendar.badge.clock")
                    }
                }
            } footer: {
                Text("Recurring or timed checks \(assistant.name.isEmpty ? "this assistant" : assistant.name) runs on device and sends notifications for.")
            }

            Section {
                Toggle(isOn: $assistant.nativeToolsEnabled) {
                    Label("Web search, web pages & time", systemImage: "globe")
                }
                ForEach(servers) { server in
                    Toggle(isOn: binding(for: server)) {
                        HStack(spacing: 12) {
                            MCPIcon(symbol: server.displaySymbol, tint: server.tint, size: 32)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(server.name)
                                if app.mcp.status(of: server) == .needsSignIn {
                                    Label("Sign in required", systemImage: "exclamationmark.circle.fill")
                                        .font(.caption).foregroundStyle(.orange)
                                } else {
                                    Text(server.summary.isEmpty ? server.url : server.summary)
                                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                }
                            }
                        }
                    }
                    .disabled(!server.enabled)
                }
                NavigationLink {
                    MCPGalleryView()
                } label: {
                    Label("Browse MCP Gallery", systemImage: "square.grid.2x2")
                }
                NavigationLink {
                    MCPServersView()
                } label: {
                    Label("Manage MCP Servers", systemImage: "server.rack")
                }
            } header: {
                Text("Tools")
            } footer: {
                Text("MCP servers give this assistant extra abilities. Their tools are discovered when a conversation starts.")
            }

            if let onDelete {
                Section {
                    Button("Delete Assistant", systemImage: "trash", role: .destructive) { confirmDelete = true }
                }
                .confirmationDialog("Delete \(assistant.name)?", isPresented: $confirmDelete, titleVisibility: .visible) {
                    Button("Delete", role: .destructive) {
                        onDelete()
                        dismiss()
                    }
                } message: {
                    Text("Its conversations will be deleted too.")
                }
            }
        }
        .navigationTitle(isNew ? "New Assistant" : "Edit Assistant")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Done", systemImage: "checkmark") {
                    try? context.save()
                    dismiss()
                }
                .buttonStyle(.glassProminent)
                .disabled(assistant.name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .task { if app.availableModels.isEmpty { await app.refreshModels() } }
    }

    private func skillBinding(_ skill: Skill) -> Binding<Bool> {
        Binding {
            assistant.skillIDs.contains(skill.id)
        } set: { on in
            if on { if !assistant.skillIDs.contains(skill.id) { assistant.skillIDs.append(skill.id) } }
            else { assistant.skillIDs.removeAll { $0 == skill.id } }
        }
    }

    private func binding(for server: MCPServer) -> Binding<Bool> {
        Binding {
            assistant.mcpServerIDs.contains(server.id)
        } set: { on in
            if on { if !assistant.mcpServerIDs.contains(server.id) { assistant.mcpServerIDs.append(server.id) } }
            else { assistant.mcpServerIDs.removeAll { $0 == server.id } }
        }
    }
}

struct VoicePickerView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @Binding var selection: UUID?
    @Query(sort: \VoiceProfile.createdAt) private var voices: [VoiceProfile]
    @State private var previewing: UUID?

    var body: some View {
        List {
            let custom = voices.filter { !$0.isPreset }
            if !custom.isEmpty {
                Section("My Voices") { ForEach(custom) { row($0) } }
            }
            ForEach(VoiceLanguage.allCases) { language in
                let presets = voices.filter { $0.isPreset && $0.language == language.rawValue }
                if !presets.isEmpty {
                    Section("\(language.flag) \(language.name)") { ForEach(presets) { row($0) } }
                }
            }
        }
        .navigationTitle("Choose Voice")
        .toolbar {
            NavigationLink {
                VoiceLibraryView()
            } label: {
                Label("Voice Library", systemImage: "plus")
            }
        }
    }

    private func row(_ voice: VoiceProfile) -> some View {
        HStack {
            Button {
                selection = voice.id
            } label: {
                HStack {
                    VStack(alignment: .leading) {
                        Text(voice.name)
                        Text(voice.isPreset ? voice.languageDisplayName : "Cloned · \(voice.languageDisplayName)")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if selection == voice.id {
                        Image(systemName: "checkmark").foregroundStyle(.tint)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Button {
                previewing = voice.id
                Task {
                    await app.previewVoice(VoiceLibraryView.sampleText(for: voice.language, name: nil),
                                             voice: voice.reverbVoice, language: voice.language)
                    previewing = nil
                }
            } label: {
                Image(systemName: previewing == voice.id ? "speaker.wave.2.fill" : "play.circle")
                    .symbolEffect(.variableColor.iterative, isActive: previewing == voice.id)
                    .font(.title3)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Preview \(voice.name)")
        }
    }
}
