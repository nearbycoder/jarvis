import SwiftData
import SwiftUI

/// An assistant's persistent memory: what it has learned about the user across conversations.
struct MemoryView: View {
    @Environment(\.modelContext) private var context
    @Bindable var assistant: Assistant
    @State private var editing: MemoryItem?
    @State private var adding = false
    @State private var search = ""
    @State private var confirmClear = false

    private var items: [MemoryItem] {
        let sorted = assistant.memories.sorted { $0.updatedAt > $1.updatedAt }
        let q = search.trimmingCharacters(in: .whitespaces)
        return q.isEmpty ? sorted : sorted.filter { $0.text.localizedCaseInsensitiveContains(q) }
    }

    var body: some View {
        List {
            Section {
                Toggle(isOn: $assistant.memoryEnabled) {
                    Label("Remember across conversations", systemImage: "brain")
                }
            } footer: {
                Text("\(assistant.name) saves lasting facts and preferences you share, and uses them in every conversation. Each assistant has its own memory. Stored only on this device.")
            }

            if assistant.memories.isEmpty {
                Section {
                    ContentUnavailableView {
                        Label("Nothing remembered yet", systemImage: "brain")
                    } description: {
                        Text("Tell \(assistant.name) things like “remember that I’m vegetarian” or “my sister’s name is Ana”, or add a memory here.")
                    }
                }
            } else {
                Section {
                    ForEach(items) { item in
                        Button { editing = item } label: { row(item) }
                            .buttonStyle(.plain)
                    }
                    .onDelete { offsets in
                        let current = items
                        for i in offsets { context.delete(current[i]) }
                        try? context.save()
                    }
                } header: {
                    Text(assistant.memories.count == 1 ? "1 memory" : "\(assistant.memories.count) memories")
                }
                Section {
                    Button("Forget Everything", systemImage: "trash", role: .destructive) { confirmClear = true }
                }
            }
        }
        .searchable(text: $search, prompt: "Search memories")
        .navigationTitle("Memory")
        .toolbar {
            Button("Add", systemImage: "plus") { adding = true }
        }
        .sheet(isPresented: $adding) {
            NavigationStack { MemoryEditor(assistant: assistant, item: nil) }.presentationDetents([.medium])
        }
        .sheet(item: $editing) { item in
            NavigationStack { MemoryEditor(assistant: assistant, item: item) }.presentationDetents([.medium])
        }
        .confirmationDialog("Forget everything \(assistant.name) remembers?", isPresented: $confirmClear, titleVisibility: .visible) {
            Button("Forget Everything", role: .destructive) {
                for item in assistant.memories { context.delete(item) }
                try? context.save()
            }
        }
    }

    private func row(_ item: MemoryItem) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(item.text)
            HStack(spacing: 6) {
                Image(systemName: item.source == "user" ? "person.fill" : "sparkles")
                Text(item.source == "user" ? "Added by you" : "Learned in conversation")
                Text("·")
                Text(item.updatedAt, format: .relative(presentation: .named))
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
    }
}

private struct MemoryEditor: View {
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    let assistant: Assistant
    let item: MemoryItem?
    @State private var text = ""

    var body: some View {
        Form {
            Section {
                TextField("e.g. Prefers aisle seats on flights", text: $text, axis: .vertical)
                    .lineLimit(2...6)
            } footer: {
                Text("Keep it to one short, self-contained fact.")
            }
            if let item {
                Section {
                    Button("Forget", systemImage: "trash", role: .destructive) {
                        context.delete(item)
                        try? context.save()
                        dismiss()
                    }
                }
            }
        }
        .navigationTitle(item == nil ? "New Memory" : "Edit Memory")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel", systemImage: "xmark") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) {
                Button("Save", systemImage: "checkmark") { save() }
                    .buttonStyle(.glassProminent)
                    .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .onAppear { text = item?.text ?? "" }
    }

    private func save() {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let item {
            item.text = clean
            item.updatedAt = Date()
        } else {
            context.insert(MemoryItem(text: clean, source: "user", assistant: assistant))
        }
        try? context.save()
        dismiss()
    }
}
