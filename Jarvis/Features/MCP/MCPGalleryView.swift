import SwiftData
import SwiftUI

/// Browse the curated catalog by collection and category.
struct MCPGalleryView: View {
    @Environment(\.dismiss) private var dismiss
    @Query private var servers: [MCPServer]
    @State private var search = ""
    @State private var connecting: MCPCatalogEntry?
    @State private var openCollection: MCPCollection?

    private var matches: [MCPCatalogEntry] {
        let q = search.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return MCPCatalog.entries }
        return MCPCatalog.entries.filter {
            $0.name.localizedCaseInsensitiveContains(q) || $0.summary.localizedCaseInsensitiveContains(q)
                || $0.publisher.localizedCaseInsensitiveContains(q) || $0.category.rawValue.localizedCaseInsensitiveContains(q)
        }
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 26) {
                if search.isEmpty {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Collections").font(.title3.weight(.semibold)).padding(.horizontal)
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 14) {
                                ForEach(MCPCatalog.collections) { collection in
                                    Button { openCollection = collection } label: {
                                        MCPCollectionCard(collection: collection, installed: servers)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(.horizontal)
                        }
                        .scrollClipDisabled()
                    }
                    ForEach(MCPCatalogEntry.Category.allCases) { category in
                        section(category.rawValue, symbol: category.symbol, entries: MCPCatalog.entries(in: category))
                    }
                } else if matches.isEmpty {
                    ContentUnavailableView.search(text: search)
                } else {
                    section("Results", symbol: "magnifyingglass", entries: matches)
                }
            }
            .padding(.vertical)
            .frame(maxWidth: 900)
            .frame(maxWidth: .infinity)
        }
        .background { NeutralBackground() }
        .searchable(text: $search, prompt: "Search servers")
        .navigationTitle("MCP Gallery")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Done", systemImage: "checkmark") { dismiss() }
            }
        }
        .sheet(item: $connecting) { entry in NavigationStack { MCPConnectView(entry: entry) } }
        .sheet(item: $openCollection) { collection in NavigationStack { MCPCollectionView(collection: collection) }.presentationSizing(.page) }
    }

    private func section(_ title: String, symbol: String, entries: [MCPCatalogEntry]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(title, systemImage: symbol).font(.title3.weight(.semibold)).padding(.horizontal)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 300), spacing: 12)], spacing: 12) {
                ForEach(entries) { entry in
                    Button { connecting = entry } label: {
                        MCPEntryCard(entry: entry, installed: MCPInstaller.isInstalled(entry, in: servers))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal)
        }
    }
}

struct MCPEntryCard: View {
    var entry: MCPCatalogEntry
    var installed: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            MCPIcon(symbol: entry.symbol, tint: entry.tint, size: 46)
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text(entry.name).font(.headline)
                    Spacer(minLength: 4)
                    if installed {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(Color.accentColor)
                            .accessibilityLabel("Added")
                    }
                }
                Text(entry.summary).font(.subheadline).foregroundStyle(.secondary)
                    .lineLimit(2, reservesSpace: true)
                    .multilineTextAlignment(.leading)
                MCPAuthBadge(entry: entry)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 22, style: .continuous))
    }
}

// MARK: - Collection

struct MCPCollectionView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @Query private var servers: [MCPServer]
    @Query(sort: \Assistant.sortOrder) private var assistants: [Assistant]
    let collection: MCPCollection
    @State private var connecting: MCPCatalogEntry?
    @State private var addingAll = false

    /// Entries that can be added in one tap (no token to type).
    private var quickEntries: [MCPCatalogEntry] {
        collection.entries.filter {
            if case .token(let spec) = $0.auth { return spec.optional }
            return true
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                HStack(spacing: 16) {
                    Image(systemName: collection.symbol)
                        .font(.system(size: 30, weight: .medium)).foregroundStyle(Color.accentColor)
                        .frame(width: 68, height: 68)
                        .glassEffect(.regular, in: .rect(cornerRadius: 20, style: .continuous))
                    VStack(alignment: .leading, spacing: 4) {
                        Text(collection.title).font(.title2.weight(.bold))
                        Text(collection.subtitle).foregroundStyle(.secondary)
                    }
                }
                Button {
                    addAll()
                } label: {
                    Label(addingAll ? "Adding…" : "Add All to Every Assistant", systemImage: "plus.square.on.square")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)
                .controlSize(.large)
                .disabled(addingAll || quickEntries.allSatisfy { MCPInstaller.isInstalled($0, in: servers) })
                Text("Adds every server here that doesn't need a token. Servers that need sign-in show a Sign In button in MCP Servers afterwards.")
                    .font(.footnote).foregroundStyle(.secondary)
                VStack(spacing: 12) {
                    ForEach(collection.entries) { entry in
                        Button { connecting = entry } label: {
                            MCPEntryCard(entry: entry, installed: MCPInstaller.isInstalled(entry, in: servers))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .padding()
            .frame(maxWidth: 720)
            .frame(maxWidth: .infinity)
        }
        .background { NeutralBackground() }
        .navigationTitle(collection.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) { Button("Done", systemImage: "checkmark") { dismiss() } }
        }
        .sheet(item: $connecting) { entry in NavigationStack { MCPConnectView(entry: entry) } }
    }

    private func addAll() {
        addingAll = true
        let added = quickEntries.map {
            MCPInstaller.install($0, assistants: assistants, context: context, mcp: app.mcp)
        }
        Task {
            await app.mcp.checkAll(added)
            addingAll = false
        }
    }
}

// MARK: - Connect a catalog entry

struct MCPConnectView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Query(sort: \Assistant.sortOrder) private var assistants: [Assistant]
    @Query private var servers: [MCPServer]
    let entry: MCPCatalogEntry

    @State private var token = ""
    @State private var selectedAssistants: Set<UUID> = []
    @State private var working = false
    @State private var errorMessage: String?
    @State private var connected: MCPServer?

    private var existing: MCPServer? { servers.first { $0.catalogID == entry.id } }

    var body: some View {
        Form {
            Section {
                HStack(spacing: 16) {
                    MCPIcon(symbol: entry.symbol, tint: entry.tint, size: 60)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(entry.name).font(.title3.weight(.semibold))
                        Text(entry.publisher).font(.subheadline).foregroundStyle(.secondary)
                        MCPAuthBadge(entry: entry)
                    }
                }
                Text(entry.summary)
                LabeledContent("Endpoint") {
                    Text(entry.url).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                }
                if let docs = entry.docsURL {
                    Button("Documentation", systemImage: "book") { openURL(docs) }
                }
            }

            authSection

            Section {
                ForEach(assistants) { assistant in
                    Toggle(isOn: Binding(
                        get: { selectedAssistants.contains(assistant.id) },
                        set: { on in if on { selectedAssistants.insert(assistant.id) } else { selectedAssistants.remove(assistant.id) } }
                    )) {
                        Label {
                            Text(assistant.name)
                        } icon: {
                            AssistantAvatar(symbol: assistant.symbol, tint: assistant.tint.color, size: 26)
                        }
                    }
                }
            } header: {
                Text("Use With")
            } footer: {
                Text("Its tools become available to these assistants in new conversations.")
            }

            if let server = connected ?? existing {
                Section("Status") {
                    MCPStatusPill(status: app.mcp.status(of: server))
                    ForEach(app.mcp.tools[server.id] ?? []) { tool in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(tool.name).font(.callout.monospaced())
                            if !tool.description.isEmpty {
                                Text(tool.description).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                            }
                        }
                    }
                }
            }
            if let errorMessage {
                Section { Label(errorMessage, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
            }
        }
        .navigationTitle(entry.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Close", systemImage: "xmark") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) {
                Button(action: connect) {
                    if working { ProgressView() } else { Text(actionTitle) }
                }
                .buttonStyle(.glassProminent)
                .disabled(working || !canConnect)
            }
        }
        .onAppear {
            if let existing {
                selectedAssistants = Set(assistants.filter { $0.mcpServerIDs.contains(existing.id) }.map(\.id))
            } else {
                selectedAssistants = Set(assistants.map(\.id))
            }
        }
    }

    @ViewBuilder
    private var authSection: some View {
        switch entry.auth {
        case .none:
            Section {
                Label("Works instantly — no account or key needed.", systemImage: "bolt.fill").foregroundStyle(.secondary)
            }
        case .oauth:
            Section {
                Label("You'll sign in with your \(entry.publisher) account in a secure browser sheet. Jarvis stores the access token in your Keychain and refreshes it automatically.",
                      systemImage: "person.badge.key.fill")
                    .font(.callout)
                if let existing, app.mcp.isSignedIn(existing) {
                    Button("Sign Out", systemImage: "rectangle.portrait.and.arrow.right", role: .destructive) {
                        app.mcp.signOut(existing)
                    }
                }
            } header: {
                Text("Sign-in")
            }
        case .token(let spec):
            Section {
                SecureField(spec.optional ? "\(spec.label) (optional)" : spec.label, text: $token)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .textContentType(.password)
                if let help = spec.helpURL {
                    Button("Get a \(spec.label.lowercased())", systemImage: "arrow.up.right.square") { openURL(help) }
                }
            } header: {
                Text("Credentials")
            } footer: {
                Text("Sent as the \(spec.header) header\(spec.prefix.isEmpty ? "" : " (\(spec.prefix.trimmingCharacters(in: .whitespaces)) …)"). Stored only in this device's Keychain.\(spec.optional ? " The server works without it at lower limits." : "")")
            }
        }
    }

    private var actionTitle: String {
        if existing != nil { return entry.auth == .oauth && !(existing.map(app.mcp.isSignedIn) ?? false) ? "Sign In" : "Save" }
        return entry.auth == .oauth ? "Sign In" : "Add"
    }

    private var canConnect: Bool {
        if case .token(let spec) = entry.auth, !spec.optional, existing == nil {
            return !token.trimmingCharacters(in: .whitespaces).isEmpty
        }
        return true
    }

    private func connect() {
        errorMessage = nil
        working = true
        // Apply the assistant selection (adds and removes).
        let chosen = assistants.filter { selectedAssistants.contains($0.id) }
        let server = MCPInstaller.install(entry, token: token, assistants: chosen, context: context, mcp: app.mcp)
        for assistant in assistants where !selectedAssistants.contains(assistant.id) {
            assistant.mcpServerIDs.removeAll { $0 == server.id }
        }
        try? context.save()
        connected = server
        Task {
            defer { working = false }
            do {
                if entry.auth == .oauth, !app.mcp.isSignedIn(server) {
                    try await app.mcp.signIn(server)
                } else {
                    await app.mcp.check(server)
                }
                switch app.mcp.status(of: server) {
                case .connected: dismiss()
                case .failed(let message): errorMessage = message
                case .needsSignIn where entry.auth != .oauth:
                    errorMessage = "The server rejected the credentials. Check the token and try again."
                default: break
                }
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}
