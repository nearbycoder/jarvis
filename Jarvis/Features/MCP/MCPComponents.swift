import SwiftData
import SwiftUI

/// Rounded glass tile with a server's symbol (monochrome, so the gallery stays calm).
struct MCPIcon: View {
    var symbol: String
    var tint: Color = .primary
    var size: CGFloat = 40

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size * 0.42, weight: .medium))
            .foregroundStyle(.primary.opacity(0.85))
            .frame(width: size, height: size)
            .glassEffect(.regular, in: .rect(cornerRadius: size * 0.3, style: .continuous))
            .accessibilityHidden(true)
    }
}

/// "No sign-in" / "Sign in" / "API token" capsule.
struct MCPAuthBadge: View {
    var entry: MCPCatalogEntry

    var body: some View {
        Label(entry.authLabel, systemImage: entry.authSymbol)
            .font(.caption2.weight(.medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(.quaternary.opacity(0.6), in: .capsule)
    }
}

/// Connection status of a configured server.
struct MCPStatusPill: View {
    var status: MCPService.Status

    var body: some View {
        HStack(spacing: 5) {
            if status == .checking || status == .signingIn {
                ProgressView().controlSize(.mini)
            } else {
                Circle().fill(color).frame(width: 7, height: 7)
            }
            Text(status.label)
        }
        .font(.caption.weight(.medium))
        .foregroundStyle(.secondary)
    }

    private var color: Color {
        switch status {
        case .connected: .green
        case .needsSignIn: .orange
        case .failed: .red
        default: .gray
        }
    }
}

extension MCPServer {
    var tint: Color { catalogEntry?.tint ?? .accentColor }
    var displaySymbol: String { catalogEntry?.symbol ?? symbol }
}

/// Adds gallery entries as configured servers.
@MainActor
enum MCPInstaller {
    /// Creates (or reuses) the server for `entry`, stores an optional token and enables it for
    /// the given assistants. Returns the server; call `MCPService.signIn` / `check` afterwards.
    @discardableResult
    static func install(_ entry: MCPCatalogEntry, token: String? = nil, assistants: [Assistant],
                        context: ModelContext, mcp: MCPService) -> MCPServer {
        let existing = (try? context.fetch(FetchDescriptor<MCPServer>()))?.first { $0.catalogID == entry.id }
        let server = existing ?? MCPServer(name: entry.name, url: entry.url)
        if existing == nil {
            server.catalogID = entry.id
            server.symbol = entry.symbol
            server.summary = entry.summary
            server.usesOAuth = entry.auth == .oauth
            context.insert(server)
        }
        if case .token(let spec) = entry.auth, let token = token?.trimmingCharacters(in: .whitespacesAndNewlines), !token.isEmpty {
            var headers = mcp.headers(for: server)
            headers[spec.header] = token.hasPrefix(spec.prefix) ? token : spec.prefix + token
            mcp.setHeaders(headers, for: server)
        }
        for assistant in assistants where !assistant.mcpServerIDs.contains(server.id) {
            assistant.mcpServerIDs.append(server.id)
        }
        try? context.save()
        return server
    }

    static func isInstalled(_ entry: MCPCatalogEntry, in servers: [MCPServer]) -> Bool {
        servers.contains { $0.catalogID == entry.id }
    }
}
