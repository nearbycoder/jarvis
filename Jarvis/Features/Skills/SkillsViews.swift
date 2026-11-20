import SwiftData
import SwiftUI

// MARK: - Library

/// All skills: created by you, by an assistant, or installed from skills.sh.
struct SkillsLibraryView: View {
    @Environment(\.modelContext) private var context
    @Query(sort: \Skill.name) private var skills: [Skill]
    @State private var editing: Skill?
    @State private var creating = false
    @State private var browsing = false
    @State private var search = ""

    private var filtered: [Skill] {
        let q = search.trimmingCharacters(in: .whitespaces)
        return q.isEmpty ? skills : skills.filter {
            $0.name.localizedCaseInsensitiveContains(q) || $0.summary.localizedCaseInsensitiveContains(q)
        }
    }

    var body: some View {
        List {
            Section {
                Button { browsing = true } label: {
                    HStack(spacing: 14) {
                        Image(systemName: "square.stack.3d.up.fill")
                            .font(.system(size: 20, weight: .medium))
                            .foregroundStyle(Color.accentColor)
                            .frame(width: 44, height: 44)
                            .glassEffect(.regular, in: .rect(cornerRadius: 12, style: .continuous))
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Browse skills.sh").font(.headline)
                            Text("The open directory of agent skills").font(.subheadline).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                    }
                }
                .buttonStyle(.plain)
            } footer: {
                Text("Tip: ask an assistant to “make a skill that…” and it will write and save one for you.")
            }

            if skills.isEmpty {
                ContentUnavailableView {
                    Label("No skills yet", systemImage: "wand.and.stars")
                } description: {
                    Text("Skills are saved procedures your assistants load when a request matches — a morning briefing, a trip-planning checklist, a writing style.")
                } actions: {
                    Button("New Skill", systemImage: "plus") { creating = true }.buttonStyle(.glassProminent)
                }
            } else {
                Section(skills.count == 1 ? "1 skill" : "\(skills.count) skills") {
                    ForEach(filtered) { skill in
                        Button { editing = skill } label: { SkillRow(skill: skill) }
                            .buttonStyle(.plain)
                    }
                    .onDelete { offsets in
                        let current = filtered
                        for i in offsets { delete(current[i]) }
                    }
                }
            }
        }
        .searchable(text: $search, prompt: "Search skills")
        .navigationTitle("Skills")
        .toolbar {
            Button("New Skill", systemImage: "plus") { creating = true }
        }
        .sheet(isPresented: $creating) { NavigationStack { SkillEditorView(skill: nil) } }
        .sheet(item: $editing) { skill in NavigationStack { SkillEditorView(skill: skill) } }
        .sheet(isPresented: $browsing) { NavigationStack { SkillsDirectoryView() }.presentationSizing(.page) }
    }

    private func delete(_ skill: Skill) {
        for assistant in (try? context.fetch(FetchDescriptor<Assistant>())) ?? [] {
            assistant.skillIDs.removeAll { $0 == skill.id }
        }
        context.delete(skill)
        try? context.save()
    }
}

struct SkillRow: View {
    let skill: Skill
    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 32, height: 32)
                .glassEffect(.regular, in: .rect(cornerRadius: 9, style: .continuous))
            VStack(alignment: .leading, spacing: 3) {
                Text(skill.name).font(.body.weight(.medium).monospaced())
                Text(skill.summary).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                Text(skill.sourceID ?? skill.originLabel).font(.caption).foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
    }

    private var icon: String {
        switch skill.origin {
        case "assistant": "sparkles"
        case "skills.sh": "square.stack.3d.up"
        default: "pencil"
        }
    }
}

// MARK: - Editor

struct SkillEditorView: View {
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @Query(sort: \Assistant.sortOrder) private var assistants: [Assistant]
    let skill: Skill?

    @State private var name = ""
    @State private var summary = ""
    @State private var instructions = ""
    @State private var selected: Set<UUID> = []
    @State private var viewingFile: String?
    @State private var confirmDelete = false

    private static let template = """
    1. Call `current_datetime` to know today's date.
    2. Call `web_search` for …
    3. Summarize the results in two or three spoken sentences.
    """

    var body: some View {
        Form {
            Section {
                TextField("name (e.g. morning-briefing)", text: $name)
                    .font(.body.monospaced())
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                TextField("When should the assistant use this skill?", text: $summary, axis: .vertical)
                    .lineLimit(2...5)
            } header: {
                Text("Skill")
            } footer: {
                Text("The description is always visible to the assistant; it decides when to load the full instructions.")
            }

            Section {
                TextEditor(text: $instructions)
                    .font(.callout.monospaced())
                    .frame(minHeight: 220)
                    .overlay(alignment: .topLeading) {
                        if instructions.isEmpty {
                            Text(Self.template).font(.callout.monospaced()).foregroundStyle(.tertiary)
                                .padding(.top, 8).padding(.leading, 5).allowsHitTesting(false)
                        }
                    }
            } header: {
                Text("Instructions")
            } footer: {
                Text("Markdown. Write numbered steps and name the tools to call — including MCP tools (mcp__server__tool) — so the skill works like a saved tool sequence.")
            }

            if let skill, !skill.files.isEmpty {
                Section("Bundled Files") {
                    ForEach(skill.files.keys.sorted(), id: \.self) { path in
                        Button {
                            viewingFile = path
                        } label: {
                            Label(path, systemImage: path.hasSuffix(".md") ? "doc.text" : "doc.plaintext")
                                .font(.callout.monospaced())
                        }
                    }
                }
            }

            Section("Use With") {
                ForEach(assistants) { assistant in
                    Toggle(isOn: Binding(
                        get: { selected.contains(assistant.id) },
                        set: { on in if on { selected.insert(assistant.id) } else { selected.remove(assistant.id) } }
                    )) {
                        Label { Text(assistant.name) } icon: {
                            AssistantAvatar(symbol: assistant.symbol, tint: assistant.tint.color, size: 26)
                        }
                    }
                }
            }

            if let skill {
                Section {
                    LabeledContent("Source", value: skill.sourceID ?? skill.originLabel)
                    LabeledContent("Updated") { Text(skill.updatedAt, format: .relative(presentation: .named)) }
                    ShareLink(item: skill.markdown, preview: SharePreview("\(skill.name)/SKILL.md")) {
                        Label("Export SKILL.md", systemImage: "square.and.arrow.up")
                    }
                    Button("Delete Skill", systemImage: "trash", role: .destructive) { confirmDelete = true }
                }
            }
        }
        .navigationTitle(skill == nil ? "New Skill" : name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel", systemImage: "xmark") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) {
                Button("Save", systemImage: "checkmark") { save() }
                    .buttonStyle(.glassProminent)
                    .disabled([name, summary, instructions].contains { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
            }
        }
        .sheet(item: Binding(get: { viewingFile.map { FileRef(path: $0) } }, set: { viewingFile = $0?.path })) { ref in
            NavigationStack {
                ScrollView {
                    Text(skill?.files[ref.path] ?? "").font(.footnote.monospaced()).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading).padding()
                }
                .navigationTitle(ref.path).navigationBarTitleDisplayMode(.inline)
                .toolbar { Button("Done", systemImage: "checkmark") { viewingFile = nil } }
            }
        }
        .confirmationDialog("Delete \(name)?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                if let skill {
                    for assistant in assistants { assistant.skillIDs.removeAll { $0 == skill.id } }
                    context.delete(skill)
                    try? context.save()
                }
                dismiss()
            }
        }
        .onAppear {
            if let skill {
                name = skill.name
                summary = skill.summary
                instructions = skill.instructions
                selected = Set(assistants.filter { $0.skillIDs.contains(skill.id) }.map(\.id))
            } else {
                selected = Set(assistants.map(\.id))
            }
        }
    }

    private struct FileRef: Identifiable { let path: String; var id: String { path } }

    private func save() {
        let target = skill ?? {
            let s = Skill(name: "", summary: "", instructions: "", origin: "user")
            context.insert(s)
            return s
        }()
        target.name = SkillMarkdown.slug(name)
        target.summary = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        target.instructions = instructions.trimmingCharacters(in: .whitespacesAndNewlines)
        target.updatedAt = Date()
        for assistant in assistants {
            let on = selected.contains(assistant.id), has = assistant.skillIDs.contains(target.id)
            if on && !has { assistant.skillIDs.append(target.id) }
            if !on && has { assistant.skillIDs.removeAll { $0 == target.id } }
        }
        try? context.save()
        dismiss()
    }
}

// MARK: - skills.sh directory

struct SkillsDirectoryView: View {
    @Environment(\.dismiss) private var dismiss
    @Query private var installed: [Skill]
    @State private var query = ""
    @State private var results: [SkillsDirectory.Result] = []
    @State private var loading = false
    @State private var errorMessage: String?
    @State private var preview: SkillsDirectory.Result?
    @State private var searchTask: Task<Void, Never>?

    private static let topics = ["writing", "research", "email", "travel", "productivity", "finance",
                                 "health", "cooking", "learning", "marketing", "pdf", "design"]

    var body: some View {
        List {
            if query.trimmingCharacters(in: .whitespaces).count < 2 {
                Section {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(Self.topics, id: \.self) { topic in
                                Button(topic.capitalized) { query = topic }
                                    .buttonStyle(.glass)
                                    .controlSize(.small)
                            }
                        }
                    }
                    .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                } header: {
                    Text("Topics")
                } footer: {
                    Text("skills.sh indexes public agent skills (SKILL.md) from GitHub and ranks them by installs. Skills that rely on scripts or desktop tools may only partly apply on iPhone.")
                }
            }
            if loading && results.isEmpty {
                HStack { Spacer(); ProgressView(); Spacer() }
            }
            if let errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary)
            }
            if !results.isEmpty {
                Section("Results") {
                    ForEach(results) { result in
                        Button { preview = result } label: { resultRow(result) }
                            .buttonStyle(.plain)
                    }
                }
            } else if !loading, query.count >= 2, errorMessage == nil {
                ContentUnavailableView.search(text: query)
            }
        }
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search skills.sh")
        .onChange(of: query) { _, _ in scheduleSearch() }
        .navigationTitle("skills.sh")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) { Button("Done", systemImage: "checkmark") { dismiss() } }
        }
        .sheet(item: $preview) { result in NavigationStack { SkillPreviewView(result: result) } }
    }

    private func resultRow(_ result: SkillsDirectory.Result) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(result.name).font(.body.weight(.medium).monospaced())
                Text(result.source).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if installed.contains(where: { $0.sourceID == result.id }) {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(Color.accentColor)
            }
            Label(result.installs.formatted(.number.notation(.compactName)), systemImage: "arrow.down.circle")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .labelStyle(.titleAndIcon)
        }
        .contentShape(Rectangle())
    }

    private func scheduleSearch() {
        searchTask?.cancel()
        let q = query
        guard q.trimmingCharacters(in: .whitespaces).count >= 2 else { results = []; errorMessage = nil; return }
        searchTask = Task {
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            loading = true
            defer { loading = false }
            do {
                let found = try await SkillsDirectory.search(q)
                guard !Task.isCancelled else { return }
                results = found
                errorMessage = nil
            } catch {
                guard !Task.isCancelled else { return }
                errorMessage = error.localizedDescription
            }
        }
    }
}

struct SkillPreviewView: View {
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Query(sort: \Assistant.sortOrder) private var assistants: [Assistant]
    let result: SkillsDirectory.Result

    @State private var package: SkillsDirectory.Package?
    @State private var errorMessage: String?
    @State private var selected: Set<UUID> = []
    @State private var installedSkill: Skill?

    var body: some View {
        Form {
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    Text(result.name).font(.title3.weight(.semibold).monospaced())
                    Text("\(result.source) · \(result.installs.formatted()) installs").font(.subheadline).foregroundStyle(.secondary)
                }
                if let package {
                    Text(package.description)
                } else if let errorMessage {
                    Label(errorMessage, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary)
                } else {
                    HStack { ProgressView(); Text("Loading SKILL.md…").foregroundStyle(.secondary) }
                }
                Button("View on skills.sh", systemImage: "safari") { openURL(result.pageURL) }
            }
            if let package {
                Section("Instructions") {
                    Text(LocalizedStringKey(String(package.instructions.prefix(4000))))
                        .font(.callout)
                        .textSelection(.enabled)
                    if package.instructions.count > 4000 {
                        Text("… \(package.instructions.count - 4000) more characters").font(.caption).foregroundStyle(.secondary)
                    }
                }
                if !package.files.isEmpty {
                    Section("Bundled Files") {
                        ForEach(package.files.keys.sorted(), id: \.self) { path in
                            Label(path, systemImage: "doc.text").font(.callout.monospaced())
                        }
                    }
                }
                Section("Use With") {
                    ForEach(assistants) { assistant in
                        Toggle(isOn: Binding(
                            get: { selected.contains(assistant.id) },
                            set: { on in if on { selected.insert(assistant.id) } else { selected.remove(assistant.id) } }
                        )) {
                            Label { Text(assistant.name) } icon: {
                                AssistantAvatar(symbol: assistant.symbol, tint: assistant.tint.color, size: 26)
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle("Skill")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Close", systemImage: "xmark") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) {
                Button(installedSkill == nil ? "Install" : "Installed") { install() }
                    .buttonStyle(.glassProminent)
                    .disabled(package == nil || installedSkill != nil)
            }
        }
        .task {
            selected = Set(assistants.map(\.id))
            do { package = try await SkillsDirectory.download(result.id) } catch { errorMessage = error.localizedDescription }
        }
    }

    private func install() {
        guard let package else { return }
        let chosen = assistants.filter { selected.contains($0.id) }
        installedSkill = SkillsDirectory.install(package, installs: result.installs, for: chosen, context: context)
        dismiss()
    }
}
