import SwiftData
import SwiftUI

/// Add a custom server or edit an existing one: URL, OAuth sign-in, custom headers (Keychain),
/// connection test with tool list, and which assistants use it.
struct MCPServerEditor: View {
    @Environment(AppModel.self) private var app
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @Query(sort: \Assistant.sortOrder) private var assistants: [Assistant]
    let server: MCPServer?

    @State private var name = ""
    @State private var url = ""
    @State private var enabled = true
    @State private var usesOAuth = false
    @State private var headers: [HeaderRow] = []
    @State private var selectedAssistants: Set<UUID> = []
    @State private var working: Working?
    @State private var message: (text: String, isError: Bool)?
    @State private var confirmDelete = false
    /// The record being edited (created on first save/test for new servers).
    @State private var draft: MCPServer?

    enum Working { case detecting, testing, signingIn }

    struct HeaderRow: Identifiable, Equatable {
        let id = UUID()
        var key: String
        var value: String
    }

    private static let presets: [(String, String, String)] = [
        ("Bearer token", "Authorization", "Bearer "),
        ("API key (X-API-Key)", "X-API-Key", ""),
        ("Basic auth", "Authorization", "Basic "),
        ("Custom header", "", ""),
    ]

    private var target: MCPServer? { server ?? draft }
    private var validURL: URL? {
        guard let u = URL(string: url.trimmingCharacters(in: .whitespaces)), u.scheme?.hasPrefix("http") == true, u.host() != nil else { return nil }
        return u
    }

    var body: some View {
        Form {
            Section {
                TextField("Name", text: $name)
                TextField("https://example.com/mcp", text: $url)
                    .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                Toggle("Enabled", isOn: $enabled)
            } footer: {
                Text("Remote MCP servers using Streamable HTTP. Legacy SSE-only endpoints aren't supported.")
            }

            Section {
                Picker("Authentication", selection: $usesOAuth) {
                    Text("None / headers").tag(false)
                    Text("Sign in (OAuth)").tag(true)
                }
                if usesOAuth {
                    if let target, app.mcp.isSignedIn(target) {
                        Label("Signed in", systemImage: "checkmark.seal.fill").foregroundStyle(.green)
                        Button("Sign Out", systemImage: "rectangle.portrait.and.arrow.right", role: .destructive) {
                            app.mcp.signOut(target)
                        }
                    } else {
                        Button {
                            run(.signingIn)
                        } label: {
                            HStack { Label("Sign In", systemImage: "person.badge.key.fill"); Spacer(); if working == .signingIn { ProgressView() } }
                        }
                        .disabled(validURL == nil || working != nil)
                    }
                }
                Button {
                    run(.detecting)
                } label: {
                    HStack { Label("Detect Automatically", systemImage: "wand.and.stars"); Spacer(); if working == .detecting { ProgressView() } }
                }
                .disabled(validURL == nil || working != nil)
            } header: {
                Text("Authentication")
            } footer: {
                Text("OAuth uses the MCP authorization spec: Jarvis discovers the server's sign-in, registers itself, and keeps the token in your Keychain, refreshing it automatically.")
            }

            Section {
                ForEach($headers) { $row in
                    VStack(alignment: .leading, spacing: 6) {
                        TextField("Header name", text: $row.key)
                            .font(.callout.monospaced())
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                        SecureField("Value", text: $row.value)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                    }
                    .padding(.vertical, 2)
                }
                .onDelete { headers.remove(atOffsets: $0) }
                Menu {
                    ForEach(Self.presets, id: \.0) { preset in
                        Button(preset.0) { headers.append(HeaderRow(key: preset.1, value: preset.2)) }
                    }
                } label: {
                    Label("Add Header", systemImage: "plus")
                }
            } header: {
                Text("Headers")
            } footer: {
                Text(usesOAuth
                     ? "Optional extra headers. The OAuth Authorization header is added automatically."
                     : "For API-key servers, add e.g. Authorization: Bearer <token>. Values are stored in the Keychain.")
            }

            Section {
                Button {
                    run(.testing)
                } label: {
                    HStack { Label("Test Connection", systemImage: "antenna.radiowaves.left.and.right"); Spacer(); if working == .testing { ProgressView() } }
                }
                .disabled(validURL == nil || working != nil)
                if let target {
                    MCPStatusPill(status: app.mcp.status(of: target))
                    ForEach(app.mcp.tools[target.id] ?? []) { tool in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(tool.name).font(.callout.monospaced())
                            if !tool.description.isEmpty {
                                Text(tool.description).font(.caption).foregroundStyle(.secondary).lineLimit(3)
                            }
                        }
                    }
                }
                if let message {
                    Label(message.text, systemImage: message.isError ? "exclamationmark.triangle.fill" : "info.circle.fill")
                        .foregroundStyle(message.isError ? .orange : .secondary)
                        .font(.callout)
                }
            } header: {
                Text("Connection")
            }

            Section("Use With") {
                ForEach(assistants) { assistant in
                    Toggle(isOn: Binding(
                        get: { selectedAssistants.contains(assistant.id) },
                        set: { on in if on { selectedAssistants.insert(assistant.id) } else { selectedAssistants.remove(assistant.id) } }
                    )) {
                        Label { Text(assistant.name) } icon: {
                            AssistantAvatar(symbol: assistant.symbol, tint: assistant.tint.color, size: 26)
                        }
                    }
                }
            }

            if server != nil {
                Section {
                    Button("Delete Server", systemImage: "trash", role: .destructive) { confirmDelete = true }
                }
            }
        }
        .navigationTitle(server == nil ? "Add MCP Server" : name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel", systemImage: "xmark") {
                    if server == nil, let draft { app.mcp.forget(draft); context.delete(draft); try? context.save() }
                    dismiss()
                }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Save", systemImage: "checkmark") {
                    _ = persist()
                    dismiss()
                }
                .buttonStyle(.glassProminent)
                .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty || validURL == nil)
            }
        }
        .confirmationDialog("Delete \(name)?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                if let server {
                    for assistant in assistants { assistant.mcpServerIDs.removeAll { $0 == server.id } }
                    app.mcp.forget(server)
                    context.delete(server)
                    try? context.save()
                }
                dismiss()
            }
        } message: {
            Text("Its saved tokens and keys are removed from this device.")
        }
        .onAppear(perform: load)
    }

    private func load() {
        guard let server else {
            selectedAssistants = Set(assistants.map(\.id))
            return
        }
        name = server.name
        url = server.url
        enabled = server.enabled
        usesOAuth = server.usesOAuth
        headers = app.mcp.headers(for: server).sorted { $0.key < $1.key }.map { HeaderRow(key: $0.key, value: $0.value) }
        selectedAssistants = Set(assistants.filter { $0.mcpServerIDs.contains(server.id) }.map(\.id))
    }

    /// Writes the form into the record (creating it for new servers) and returns it.
    private func persist() -> MCPServer {
        let record = target ?? {
            let s = MCPServer(name: name, url: url)
            context.insert(s)
            draft = s
            return s
        }()
        let newURL = url.trimmingCharacters(in: .whitespaces)
        if !record.url.isEmpty, record.url != newURL { app.mcp.resetAuthorization(record) }
        record.name = name.trimmingCharacters(in: .whitespaces).isEmpty ? (validURL?.host() ?? "MCP Server") : name.trimmingCharacters(in: .whitespaces)
        record.url = newURL
        record.enabled = enabled
        record.usesOAuth = usesOAuth
        app.mcp.setHeaders(Dictionary(headers.filter { !$0.key.isEmpty }.map { ($0.key.trimmingCharacters(in: .whitespaces), $0.value) },
                                      uniquingKeysWith: { $1 }), for: record)
        for assistant in assistants {
            let on = selectedAssistants.contains(assistant.id)
            let has = assistant.mcpServerIDs.contains(record.id)
            if on && !has { assistant.mcpServerIDs.append(record.id) }
            if !on && has { assistant.mcpServerIDs.removeAll { $0 == record.id } }
        }
        try? context.save()
        return record
    }

    private func run(_ action: Working) {
        if name.trimmingCharacters(in: .whitespaces).isEmpty, let host = validURL?.host() { name = host }
        let record = persist()
        message = nil
        working = action
        Task {
            defer { working = nil }
            switch action {
            case .signingIn:
                do { try await app.mcp.signIn(record) } catch { message = (error.localizedDescription, true) }
            case .testing:
                let status = await app.mcp.check(record)
                if case .failed(let text) = status { message = (text, true) }
                if status == .needsSignIn {
                    message = usesOAuth ? ("Sign in to use this server.", false)
                                        : ("The server needs authorization. Switch to “Sign in (OAuth)” or add a token header.", true)
                }
            case .detecting:
                guard let u = validURL else { return }
                switch await MCPService.preflight(url: u, headers: [:]) {
                case .ok:
                    message = ("This server works without sign-in.", false)
                    await app.mcp.check(record)
                case .needsAuth(let challenge):
                    usesOAuth = true
                    record.usesOAuth = true
                    try? context.save()
                    message = (challenge.resourceMetadataURL != nil
                               ? "This server supports OAuth sign-in. Tap Sign In."
                               : "This server requires authorization. Try Sign In, or add a token header if it doesn't support app sign-in.", false)
                case .failed(let text):
                    message = (text, true)
                }
            }
        }
    }
}
