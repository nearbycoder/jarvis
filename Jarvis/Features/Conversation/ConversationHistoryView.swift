import SwiftData
import SwiftUI

struct ConversationHistoryView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    let assistant: Assistant
    var onSelect: (Conversation) -> Void
    /// This assistant's non-empty conversations, newest first. SwiftData keeps the list current, so
    /// rendering doesn't filter, sort or load every conversation's messages.
    @Query private var conversations: [Conversation]

    init(assistant: Assistant, onSelect: @escaping (Conversation) -> Void) {
        self.assistant = assistant
        self.onSelect = onSelect
        let assistantID = assistant.id
        _conversations = Query(filter: #Predicate<Conversation> { $0.assistant?.id == assistantID && !$0.messages.isEmpty },
                               sort: \.updatedAt, order: .reverse)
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
                        LatestMessageText(conversationID: conversation.id)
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

/// The newest message of a conversation as one line of text, read with a one-row query that
/// SwiftData refreshes when a message arrives. Showing a preview never loads the conversation.
struct LatestMessageText: View {
    @Query private var latest: [ChatMessage]
    private let fallback: String

    init(conversationID: UUID, fallback: String = "") {
        self.fallback = fallback
        _latest = Query(ChatMessage.latest(in: conversationID))
    }

    var body: some View {
        Text(latest.first?.text ?? fallback)
    }
}
