import SwiftData
import SwiftUI

/// MCP hub: collections, the gallery, and the user's configured servers with live status.
struct MCPServersView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.modelContext) private var context
    @Query(sort: \MCPServer.createdAt) private var servers: [MCPServer]
    @State private var editing: MCPServer?
    @State private var creating = false
    @State private var showGallery = false
    @State private var openCollection: MCPCollection?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 26) {
                galleryBanner
                collections
                yourServers
            }
            .padding(.vertical)
            .frame(maxWidth: 820)
            .frame(maxWidth: .infinity)
        }
        .background { NeutralBackground() }
        .navigationTitle("MCP Servers")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Button("Browse Gallery", systemImage: "square.grid.2x2") { showGallery = true }
                    Button("Custom Server…", systemImage: "plus") { creating = true }
                } label: {
                    Label("Add", systemImage: "plus")
                }
            }
        }
        .sheet(isPresented: $creating) { NavigationStack { MCPServerEditor(server: nil) } }
        .sheet(item: $editing) { server in NavigationStack { MCPServerEditor(server: server) } }
        .sheet(isPresented: $showGallery) { NavigationStack { MCPGalleryView() }.presentationSizing(.page) }
        .sheet(item: $openCollection) { collection in NavigationStack { MCPCollectionView(collection: collection) }.presentationSizing(.page) }
        .task { await app.mcp.checkAll(servers) }
        .refreshable { await app.mcp.checkAll(servers) }
    }

    private var galleryBanner: some View {
        Button { showGallery = true } label: {
            HStack(spacing: 16) {
                Image(systemName: "puzzlepiece.extension.fill")
                    .font(.system(size: 28, weight: .medium))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 60, height: 60)
                    .glassEffect(.regular, in: .rect(cornerRadius: 18, style: .continuous))
                VStack(alignment: .leading, spacing: 4) {
                    Text("MCP Gallery").font(.title3.weight(.semibold))
                    Text("\(MCPCatalog.entries.count) ready-to-connect servers — web search, docs, tasks, notes, code, payments and more.")
                        .font(.subheadline).foregroundStyle(.secondary)
                        .multilineTextAlignment(.leading)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").foregroundStyle(.tertiary)
            }
            .padding(18)
            .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 28, style: .continuous))
        }
        .buttonStyle(.plain)
        .padding(.horizontal)
    }

    private var collections: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Collections").font(.title3.weight(.semibold)).padding(.horizontal)
            ScrollView(.horizontal, showsIndicators: false) {
                GlassEffectContainer(spacing: 14) {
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
            }
            .scrollClipDisabled()
        }
    }

    private var yourServers: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Your Servers").font(.title3.weight(.semibold))
                Spacer()
                Button("Custom", systemImage: "plus") { creating = true }
                    .buttonStyle(.glass)
                    .controlSize(.small)
            }
            .padding(.horizontal)

            if servers.isEmpty {
                GlassCard {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("No servers yet").font(.headline)
                        Text("Pick a collection above or browse the gallery. Servers marked “No sign-in” work instantly; others sign in with your account or an API token.")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal)
            } else {
                VStack(spacing: 10) {
                    ForEach(servers) { server in
                        Button { editing = server } label: { row(server) }
                            .buttonStyle(.plain)
                            .contextMenu {
                                Button("Check Connection", systemImage: "arrow.clockwise") { Task { await app.mcp.check(server) } }
                                Button(server.enabled ? "Disable" : "Enable", systemImage: server.enabled ? "pause.circle" : "play.circle") {
                                    server.enabled.toggle(); try? context.save()
                                }
                                Button("Delete", systemImage: "trash", role: .destructive) { delete(server) }
                            }
                    }
                }
                .padding(.horizontal)
                Text("Turn servers on per assistant in the assistant editor. Their tools reach the model as mcp__server__tool.")
                    .font(.footnote).foregroundStyle(.secondary).padding(.horizontal)
            }
        }
    }

    private func row(_ server: MCPServer) -> some View {
        HStack(spacing: 14) {
            MCPIcon(symbol: server.displaySymbol, tint: server.tint, size: 44)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(server.name).font(.headline)
                    if server.usesOAuth { Image(systemName: "person.badge.key.fill").font(.caption).foregroundStyle(.secondary) }
                    else if !server.headerNames.isEmpty { Image(systemName: "key.fill").font(.caption).foregroundStyle(.secondary) }
                }
                Text(server.url).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 8)
            if server.enabled {
                if app.mcp.status(of: server) == .needsSignIn {
                    Button("Sign In") { Task { try? await app.mcp.signIn(server) } }
                        .buttonStyle(.glassProminent).controlSize(.small)
                } else {
                    MCPStatusPill(status: app.mcp.status(of: server))
                }
            } else {
                Text("Off").font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 22, style: .continuous))
        .opacity(server.enabled ? 1 : 0.6)
    }

    private func delete(_ server: MCPServer) {
        app.mcp.forget(server)
        context.delete(server)
        try? context.save()
    }
}

struct MCPCollectionCard: View {
    var collection: MCPCollection
    var installed: [MCPServer]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: collection.symbol)
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 40, height: 40)
                    .glassEffect(.regular, in: .rect(cornerRadius: 12, style: .continuous))
                Spacer()
                let added = collection.entries.filter { MCPInstaller.isInstalled($0, in: installed) }.count
                if added > 0 {
                    Text("\(added)/\(collection.entries.count)").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                }
            }
            Text(collection.title).font(.headline)
            Text(collection.subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(2, reservesSpace: true)
            HStack(spacing: -6) {
                ForEach(collection.entries.prefix(5)) { entry in
                    MCPIcon(symbol: entry.symbol, tint: entry.tint, size: 26)
                }
            }
        }
        .padding(16)
        .frame(width: 210, alignment: .leading)
        .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 26, style: .continuous))
    }
}
