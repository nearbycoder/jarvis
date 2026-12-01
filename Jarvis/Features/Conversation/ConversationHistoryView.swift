import SwiftData
import SwiftUI

struct ConversationHistoryView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    let assistant: Assistant
    var onSelect: (Conversation) -> Void

    private var conversations: [Conversation] {
        assistant.conversations.filter { !$0.messages.isEmpty }.sorted { $0.updatedAt > $1.updatedAt }
    }

    var body: some View {
        List {
            if conversations.isEmpty {
                ContentUnavailableView("No conversations yet", systemImage: "bubble.left.and.text.bubble.right",
                                       description: Text("Talk to \(assistant.name) and your conversations will appear here."))
            }
            ForEach(conversations) { conversation in
                Button {
                    onSelect(conversation)
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(conversation.title).font(.headline).lineLimit(1)
                        Text(conversation.latestMessage?.text ?? "")
                            .font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                        Text(conversation.updatedAt, format: .relative(presentation: .named))
                            .font(.caption).foregroundStyle(.tertiary)
                    }
                    .padding(.vertical, 2)
                }
                .buttonStyle(.plain)
            }
            .onDelete { offsets in
                let removed = offsets.map { conversations[$0] }
                if let active = app.activeConversation, removed.contains(where: { $0.id == active.conversation.id }) {
                    if let next = conversations.first(where: { candidate in !removed.contains { $0.id == candidate.id } }) {
                        active.open(next)
                    } else {
                        active.newConversation()
                    }
                }
                for conversation in removed { context.delete(conversation) }
                try? context.save()
            }
        }
        .navigationTitle("History")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Done", systemImage: "checkmark") { dismiss() }
            }
        }
    }
}
