import SwiftData
import SwiftUI

struct TranscriptView: View {
    @Bindable var controller: ConversationController
    let assistant: Assistant
    @Binding var showAccount: Bool

    var body: some View {
        TranscriptList(controller: controller, assistant: assistant, showAccount: $showAccount,
                       conversationID: controller.conversation.id)
    }
}

/// The message list. Messages come from a query SwiftData keeps sorted and up to date, so a body
/// pass costs no fetching or sorting; fast-changing state (streaming text, download progress) is
/// read by small child views so it never re-evaluates this list.
private struct TranscriptList: View {
    @Bindable var controller: ConversationController
    let assistant: Assistant
    @Binding var showAccount: Bool
    @Query private var messages: [ChatMessage]

    init(controller: ConversationController, assistant: Assistant, showAccount: Binding<Bool>, conversationID: UUID) {
        self.controller = controller
        self.assistant = assistant
        _showAccount = showAccount
        _messages = Query(filter: #Predicate<ChatMessage> { $0.conversation?.id == conversationID }, sort: \.createdAt)
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 14) {
                TranscriptSetupCards(assistant: assistant, showAccount: $showAccount)
                if messages.isEmpty {
                    TranscriptGreeting(controller: controller, assistant: assistant)
                }
                ForEach(messages) { message in
                    let isSpeakingThis = controller.phase == .speaking && !message.isUser
                        && (controller.speakingMessageID == message.id
                            || (controller.speakingMessageID == nil && message.id == messages.last?.id))
                    MessageBubble(text: message.text, isUser: message.isUser, tint: assistant.tint.color,
                                  tools: message.toolCalls, fileIDs: message.fileIDs, appIDs: message.appIDs,
                                  contextLabel: message.contextLabel,
                                  backgroundTaskTitle: message.backgroundTaskTitle,
                                  attachment: message.hasAttachment ? .init(title: message.attachmentTitle, url: message.attachmentURL) : nil,
                                  isStreaming: isSpeakingThis)
                        .id(message.id)
                }
                StreamingTranscriptArea(controller: controller, tint: assistant.tint.color)
                if let error = controller.errorMessage {
                    ErrorBanner(message: error) { controller.errorMessage = nil }
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
                Color.clear.frame(height: 1).id("bottom")
            }
            .padding(.horizontal)
            .padding(.vertical, 12)
            .animation(.smooth, value: messages.count)
            .animation(.smooth, value: controller.errorMessage)
        }
        // Short content (empty state) is centered; an empty conversation opens at the top so setup
        // cards stay visible on small screens (Duo cover display); chats stick to the newest message.
        .defaultScrollAnchor(.center, for: .alignment)
        .defaultScrollAnchor(messages.isEmpty ? .top : .bottom, for: .initialOffset)
        .defaultScrollAnchor(.bottom, for: .sizeChanges)
        .scrollDismissesKeyboard(.interactively)
        .scrollEdgeEffectStyle(.soft, for: .all)
    }
}

/// Greeting for an empty conversation; hides as soon as a first reply starts streaming.
private struct TranscriptGreeting: View {
    @Environment(AppModel.self) private var app
    let controller: ConversationController
    let assistant: Assistant

    /// Setup cards take priority over the usage hint on small screens.
    private var hasSetupCards: Bool { !app.auth.isSignedIn || app.speech.modelState != .ready }

    var body: some View {
        if !controller.isStreamingReply {
            VStack(spacing: 12) {
                AssistantAvatar(symbol: assistant.symbol, tint: assistant.tint.color, size: 56)
                Text(assistant.greeting.isEmpty ? "Hi, I'm \(assistant.name)." : assistant.greeting)
                    .font(.title3.weight(.semibold))
                    .multilineTextAlignment(.center)
                if !hasSetupCards {
                    Text("Tap the orb to talk, touch and hold to push-to-talk, or type below.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 24)
        }
    }
}

/// Sign-in and speech-model cards. Download progress ticks stay inside this view.
private struct TranscriptSetupCards: View {
    @Environment(AppModel.self) private var app
    let assistant: Assistant
    @Binding var showAccount: Bool

    var body: some View {
        if !app.auth.isSignedIn {
            SetupCard(symbol: "person.crop.circle.badge.checkmark", tint: assistant.tint.color,
                      title: "Sign in with ChatGPT",
                      detail: "Jarvis uses your ChatGPT subscription through the Pi agent harness.",
                      action: "Sign In") { showAccount = true }
        }
        switch app.speech.modelState {
        case .notInstalled:
            let option = WhisperModelOption.option(for: app.speech.selectedVariant)
            SetupCard(symbol: "waveform.badge.mic", tint: assistant.tint.color,
                      title: "Download speech recognition",
                      detail: "Whisper \(option?.title ?? "") runs on device (~\(option?.approxSizeMB ?? 150) MB).",
                      action: "Download") { Task { await app.speech.prepare() } }
        case .downloading(let fraction):
            GlassCard { DownloadProgressView(title: "Downloading Whisper…", fraction: fraction) }
        case .failed(let message):
            SetupCard(symbol: "exclamationmark.triangle", tint: .orange, title: "Speech model failed to load",
                      detail: message, action: "Retry") { Task { await app.speech.prepare() } }
        default:
            EmptyView()
        }
    }
}

struct SetupCard: View {
    var symbol: String
    var tint: Color
    var title: String
    var detail: String
    var action: String
    var perform: () -> Void

    var body: some View {
        GlassCard(tint: tint) {
            HStack(alignment: .center, spacing: 14) {
                Image(systemName: symbol)
                    .font(.title2)
                    .foregroundStyle(tint)
                    .frame(width: 36)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.headline)
                    Text(detail).font(.footnote).foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Button(action, action: perform)
                    .buttonStyle(.glassProminent)
                    .tint(tint)
            }
        }
    }
}

/// The newest words stay visible as tokens arrive, including replies with paragraph breaks.
struct LiveReplyLine: View {
    let text: String

    var body: some View {
        // Bound layout work per token for long replies. The transcript keeps the entire message.
        let tail = text.suffix(1024).split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        Text(verbatim: tail)
            .lineLimit(1)
            .truncationMode(.head)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// `LiveReplyLine` fed from the controller. Reading the text here keeps streaming tokens from
/// re-evaluating the view that hosts the caption.
struct LiveReplyCaption: View {
    let controller: ConversationController

    var body: some View {
        LiveReplyLine(text: controller.liveReplyText)
    }
}

struct MessageBubble: View {
    struct Attachment: Equatable {
        var title: String
        var url: String
    }

    var text: String
    var isUser: Bool
    var tint: Color
    var tools: [String]
    var fileIDs: [String] = []
    var appIDs: [String] = []
    var contextLabel: String = ""
    var backgroundTaskTitle: String = ""
    var attachment: Attachment?
    var isStreaming = false

    /// Images, tables and code use the full width instead of hugging the text.
    private var isWide: Bool { !isUser && (text.contains("![") || text.contains("\n|") || text.contains("```")) }

    var body: some View {
        HStack {
            if isUser { Spacer(minLength: 48) }
            VStack(alignment: isUser ? .trailing : .leading, spacing: 6) {
                if !backgroundTaskTitle.isEmpty {
                    Label("Background · \(backgroundTaskTitle)", systemImage: "cpu")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(tint)
                }
                if !tools.isEmpty {
                    HStack(spacing: 6) {
                        ForEach(tools.prefix(4), id: \.self) { name in
                            Label(prettyTool(name), systemImage: "checkmark.circle.fill")
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                if let attachment { SharedArticleCard(attachment: attachment, tint: tint) }
                if !contextLabel.isEmpty {
                    Label(contextLabel, systemImage: "app.badge")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                }
                content
                    .textSelection(.enabled)
                    .frame(maxWidth: isStreaming || isWide ? .infinity : nil, alignment: .leading)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .glassEffect(isUser ? .regular.tint(tint.opacity(0.55)) : .regular,
                                 in: .rect(cornerRadius: 20, style: .continuous))
                    .foregroundStyle(isUser ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
                    .overlay(alignment: .bottomTrailing) {
                        if isStreaming {
                            Circle().fill(tint).frame(width: 7, height: 7).offset(x: -8, y: -8)
                                .symbolEffect(.pulse)
                        }
                    }
                ForEach(fileIDs, id: \.self) { GeneratedFileCard(fileID: $0, tint: tint) }
                ForEach(appIDs, id: \.self) { CanvasAppCard(shortID: $0) }
            }
            if !isUser { Spacer(minLength: 48) }
        }
        .frame(maxWidth: .infinity, alignment: isUser ? .trailing : .leading)
    }

    @ViewBuilder
    private var content: some View {
        if isStreaming {
            LiveReplyLine(text: text)
                .padding(.trailing, 8)
        } else if isUser {
            Text(Markdown.inline(text))
        } else {
            RichText(text: text)
        }
    }

    private func prettyTool(_ name: String) -> String {
        let base = name.hasPrefix("mcp__") ? (name.split(separator: "__").last.map(String.init) ?? name) : name
        return base.replacingOccurrences(of: "_", with: " ").capitalized
    }
}

/// Isolates live streaming deltas and tool chips so token updates don't re-evaluate historical bubbles.
private struct StreamingTranscriptArea: View {
    let controller: ConversationController
    let tint: Color

    var body: some View {
        if !controller.tools.isEmpty && controller.phase != .idle {
            ToolActivityRow(tools: controller.tools, tint: tint)
        }
        if !controller.streamingText.isEmpty {
            MessageBubble(text: controller.streamingText, isUser: false, tint: tint, tools: [],
                          fileIDs: controller.streamingFileIDs, appIDs: controller.streamingAppIDs, isStreaming: true)
        } else {
            ForEach(controller.streamingFileIDs, id: \.self) { GeneratedFileCard(fileID: $0, tint: tint) }
            ForEach(controller.streamingAppIDs, id: \.self) { CanvasAppCard(shortID: $0) }
        }
    }
}

struct ToolActivityRow: View {
    var tools: [ConversationController.ToolActivity]
    var tint: Color
    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            GlassEffectContainer(spacing: 8) {
                HStack(spacing: 8) {
                    ForEach(tools) { tool in
                        GlassChip(symbol: tool.symbol, title: tool.displayName, tint: tint,
                                  isActive: tool.isRunning, isError: tool.isError)
                    }
                }
            }
        }
        .scrollClipDisabled()
    }
}

/// The article or link a request was shared with (share sheet). Tap to open it.
struct SharedArticleCard: View {
    var attachment: MessageBubble.Attachment
    var tint: Color
    @Environment(\.openURL) private var openURL

    var body: some View {
        Button {
            if let url = URL(string: attachment.url) { openURL(url) }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "doc.text.image")
                    .foregroundStyle(tint)
                VStack(alignment: .leading, spacing: 1) {
                    Text(attachment.title.isEmpty ? "Shared article" : attachment.title)
                        .font(.footnote.weight(.semibold))
                        .lineLimit(2)
                    if let host = URL(string: attachment.url)?.host() {
                        Text(host).font(.caption2).foregroundStyle(.secondary)
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(maxWidth: 300, alignment: .leading)
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 14, style: .continuous))
        .disabled(URL(string: attachment.url) == nil)
    }
}
