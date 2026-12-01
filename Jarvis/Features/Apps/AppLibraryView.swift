import SwiftData
import SwiftUI

/// App icon: the symbol on a tinted rounded square.
struct CanvasAppIcon: View {
    var symbol: String
    var tint: Color
    var size: CGFloat = 56

    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.27, style: .continuous)
            .fill(LinearGradient(colors: [tint.mix(with: .white, by: 0.15), tint.mix(with: .black, by: 0.15)],
                                 startPoint: .topLeading, endPoint: .bottomTrailing))
            .frame(width: size, height: size)
            .overlay {
                Image(systemName: UIImage(systemName: symbol) == nil ? "app.fill" : symbol)
                    .font(.system(size: size * 0.44, weight: .semibold))
                    .foregroundStyle(.white)
            }
            .accessibilityHidden(true)
    }
}

/// All of one assistant's apps (a sheet from its rail): open, pin, duplicate, delete, or start a new one.
struct AppLibraryView: View {
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @Query(sort: \CanvasApp.updatedAt, order: .reverse) private var allApps: [CanvasApp]
    let owner: Assistant
    var onOpen: (CanvasApp) -> Void
    var onNew: () -> Void
    @State private var search = ""
    @State private var deleting: CanvasApp?
    @State private var pinConflict: PinConflict?

    private var apps: [CanvasApp] { allApps.filter { $0.ownerID == owner.id } }

    private var filtered: [CanvasApp] {
        let query = search.trimmingCharacters(in: .whitespaces).lowercased()
        guard !query.isEmpty else { return apps }
        return apps.filter { $0.name.lowercased().contains(query) || $0.summary.lowercased().contains(query) }
    }

    var body: some View {
        ScrollView {
            if apps.isEmpty {
                ContentUnavailableView {
                    Label("No apps yet", systemImage: "square.grid.2x2")
                } description: {
                    Text("Ask \(owner.name) to build one — “make me a habit tracker app” — or start from scratch.")
                } actions: {
                    Button("New App", systemImage: "plus") { newApp() }
                        .buttonStyle(.glassProminent)
                }
                .padding(.top, 60)
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    Text("\(apps.filter(\.pinned).count) of \(CanvasApp.maxPinned) pinned to the rail")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 16)], spacing: 16) {
                        ForEach(filtered) { app in
                            tile(app)
                        }
                    }
                }
                .padding()
            }
        }
        .navigationTitle("\(owner.name)’s Apps")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $search, prompt: "Search apps")
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Done") { dismiss() }
            }
            ToolbarItem(placement: .primaryAction) {
                Button("New App", systemImage: "plus") { newApp() }
            }
        }
        .pinConflictDialog($pinConflict)
        .confirmationDialog("Delete \(deleting?.name ?? "app")?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            titleVisibility: .visible) {
            Button("Delete App", role: .destructive) {
                if let deleting { context.delete(deleting); try? context.save() }
                deleting = nil
            }
        }
    }

    private func tile(_ app: CanvasApp) -> some View {
        Button { onOpen(app) } label: {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top) {
                    CanvasAppIcon(symbol: app.symbol, tint: app.tint.color, size: 52)
                    Spacer()
                    if app.pinned {
                        Image(systemName: "pin.fill").font(.caption).foregroundStyle(.secondary)
                            .accessibilityLabel("Pinned")
                    }
                }
                Text(app.name).font(.headline).lineLimit(1)
                Text(app.summary.isEmpty ? "Version \(app.version)" : app.summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2, reservesSpace: true)
                    .multilineTextAlignment(.leading)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 22, style: .continuous))
        .contextMenu {
            Button("Open", systemImage: "play.rectangle") { onOpen(app) }
            Button(app.pinned ? "Unpin from Rail" : "Pin to Rail", systemImage: app.pinned ? "pin.slash" : "pin") { togglePin(app) }
            Button("Duplicate", systemImage: "plus.square.on.square") {
                let copy = CanvasApp(name: app.name + " Copy", summary: app.summary, symbol: app.symbol, tint: app.tint,
                                     html: app.html, creatorAssistantID: app.ownerID)
                context.insert(copy)
                try? context.save()
            }
            Button("Delete", systemImage: "trash", role: .destructive) { deleting = app }
        }
    }

    private func togglePin(_ app: CanvasApp) {
        if app.pinned {
            app.pinned = false
        } else if let full = app.pin(in: context) {
            pinConflict = PinConflict(app: app, pinned: full)
            return
        }
        try? context.save()
    }

    private func newApp() {
        onNew()
    }
}

/// Shown under a reply that created or changed an app; tap to open it.
struct CanvasAppCard: View {
    @Environment(AppModel.self) private var model
    @Query private var matches: [CanvasApp]

    init(shortID: String) {
        _matches = Query(filter: #Predicate<CanvasApp> { $0.shortID == shortID })
    }

    var body: some View {
        if let app = matches.first {
            Button { model.openAppRequest = app.shortID } label: {
                HStack(spacing: 12) {
                    CanvasAppIcon(symbol: app.symbol, tint: app.tint.color, size: 40)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(app.name).font(.subheadline.weight(.semibold)).lineLimit(1)
                        Text("App · version \(app.version) · Tap to open").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "arrow.up.forward.app").foregroundStyle(.secondary)
                }
                .padding(10)
                .frame(maxWidth: 360, alignment: .leading)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 16, style: .continuous))
            .accessibilityHint("Opens the app")
        }
    }
}

/// Name, description, icon and color.
struct CanvasAppDetailsEditor: View {
    @Bindable var app: CanvasApp
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var context

    private static let symbols = ["app.fill", "sparkles", "checklist", "timer", "chart.bar.fill", "chart.pie.fill", "gamecontroller.fill",
                                  "calendar", "dollarsign.circle.fill", "heart.fill", "leaf.fill", "book.fill", "music.note",
                                  "fork.knife", "figure.run", "brain.head.profile", "map.fill", "cart.fill", "note.text",
                                  "paintpalette.fill", "function", "dice.fill", "globe", "house.fill"]

    var body: some View {
        Form {
            Section {
                HStack {
                    Spacer()
                    CanvasAppIcon(symbol: app.symbol, tint: app.tint.color, size: 84)
                    Spacer()
                }
                .listRowBackground(Color.clear)
            }
            Section("Name") {
                TextField("Name", text: $app.name)
                TextField("What it does", text: $app.summary, axis: .vertical)
            }
            Section("Color") {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 36))], spacing: 12) {
                    ForEach(AssistantTint.allCases) { tint in
                        Circle().fill(tint.color).frame(width: 32, height: 32)
                            .overlay { if app.tintName == tint.rawValue { Image(systemName: "checkmark").font(.caption.bold()).foregroundStyle(.white) } }
                            .onTapGesture { app.tintName = tint.rawValue }
                            .accessibilityLabel(tint.rawValue.capitalized)
                            .accessibilityAddTraits(app.tintName == tint.rawValue ? .isSelected : [])
                    }
                }
                .padding(.vertical, 4)
            }
            Section("Icon") {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 44))], spacing: 12) {
                    ForEach(Self.symbols, id: \.self) { symbol in
                        Image(systemName: symbol)
                            .font(.title3)
                            .frame(width: 44, height: 44)
                            .background(app.symbol == symbol ? app.tint.color.opacity(0.25) : .clear, in: .rect(cornerRadius: 10))
                            .onTapGesture { app.symbol = symbol }
                            .accessibilityLabel(symbol)
                            .accessibilityAddTraits(app.symbol == symbol ? .isSelected : [])
                    }
                }
                .padding(.vertical, 4)
            }
            Section {
                LabeledContent("App id", value: app.shortID)
                LabeledContent("Version", value: "\(app.version)")
            } footer: {
                Text("Its assistant uses the id to find it — say “update \(app.name)” in that assistant’s conversation.")
            }
        }
        .navigationTitle("App Details")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Done") {
                    app.updatedAt = Date()
                    try? context.save()
                    dismiss()
                }
            }
        }
    }
}

/// Earlier versions: preview and restore.
struct CanvasVersionsView: View {
    @Bindable var app: CanvasApp
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var context

    var body: some View {
        List {
            Section {
                LabeledContent("Version \(app.version)", value: "Current")
            }
            Section("Earlier") {
                if app.history.isEmpty {
                    Text("No earlier versions yet.").foregroundStyle(.secondary)
                }
                ForEach(app.history) { old in
                    NavigationLink {
                        CanvasWebView(html: old.html, appID: app.shortID)
                            .navigationTitle("Version \(old.version)")
                            .toolbar {
                                Button("Restore") {
                                    app.commit(html: old.html, note: "Restored version \(old.version)", context: context)
                                    try? context.save()
                                    dismiss()
                                }
                            }
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Version \(old.version)").font(.body.weight(.semibold))
                            Text("\(old.createdAt.formatted(date: .abbreviated, time: .shortened)) · next: \(old.note)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .navigationTitle("Versions")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
        }
    }
}
