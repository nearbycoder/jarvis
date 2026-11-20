import SwiftUI

struct TranscriptView: View {
    @Environment(AppModel.self) private var app
    @Bindable var controller: ConversationController
    let assistant: Assistant
    @Binding var showAccount: Bool

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 14) {
                setupCards
                if controller.messages.isEmpty && controller.streamingText.isEmpty {
                    greeting
                }
                ForEach(controller.messages) { message in
                    MessageBubble(text: message.text, isUser: message.isUser, tint: assistant.tint.color,
                                  tools: message.toolCalls)
                        .id(message.id)
                }
                if !controller.tools.isEmpty && controller.phase != .idle {
                    ToolActivityRow(tools: controller.tools, tint: assistant.tint.color)
                }
                if !controller.streamingText.isEmpty {
                    MessageBubble(text: controller.streamingText, isUser: false, tint: assistant.tint.color, tools: [],
                                  isStreaming: true)
                }
                if let error = controller.errorMessage {
                    ErrorBanner(message: error) { controller.errorMessage = nil }
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
                Color.clear.frame(height: 1).id("bottom")
            }
            .padding(.horizontal)
            .padding(.vertical, 12)
            .animation(.smooth, value: controller.messages.count)
            .animation(.smooth, value: controller.errorMessage)
        }
        // Short content (empty state) is centered; an empty conversation opens at the top so setup
        // cards stay visible on small screens (Duo cover display); chats stick to the newest message.
        .defaultScrollAnchor(.center, for: .alignment)
        .defaultScrollAnchor(controller.messages.isEmpty ? .top : .bottom, for: .initialOffset)
        .defaultScrollAnchor(.bottom, for: .sizeChanges)
        .scrollDismissesKeyboard(.interactively)
        .scrollEdgeEffectStyle(.soft, for: .all)
    }

    private var greeting: some View {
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

    /// Setup cards take priority over the usage hint on small screens.
    private var hasSetupCards: Bool { !app.auth.isSignedIn || app.speech.modelState != .ready }

    @ViewBuilder
    private var setupCards: some View {
        if !app.auth.isSignedIn {
            SetupCard(symbol: "person.crop.circle.badge.checkmark", tint: assistant.tint.color,
                      title: "Sign in with ChatGPT",
                      detail: "Jarvis uses your ChatGPT subscription through the Pi agent harness.",
                      action: "Sign In") { showAccount = true }
        }
        switch app.speech.modelState {
        case .notInstalled:
            SetupCard(symbol: "waveform.badge.mic", tint: assistant.tint.color,
                      title: "Download speech recognition",
                      detail: "Whisper \(WhisperModelOption.option(for: app.speech.selectedVariant)?.title ?? "") runs on device (~\(WhisperModelOption.option(for: app.speech.selectedVariant)?.approxSizeMB ?? 150) MB).",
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

struct MessageBubble: View {
    var text: String
    var isUser: Bool
    var tint: Color
    var tools: [String]
    var isStreaming = false

    var body: some View {
        HStack {
            if isUser { Spacer(minLength: 48) }
            VStack(alignment: isUser ? .trailing : .leading, spacing: 6) {
                if !tools.isEmpty {
                    HStack(spacing: 6) {
                        ForEach(tools.prefix(4), id: \.self) { name in
                            Label(prettyTool(name), systemImage: "checkmark.circle.fill")
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                Text(attributed)
                    .textSelection(.enabled)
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
            }
            if !isUser { Spacer(minLength: 48) }
        }
        .frame(maxWidth: .infinity, alignment: isUser ? .trailing : .leading)
    }

    private var attributed: AttributedString {
        (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(text)
    }

    private func prettyTool(_ name: String) -> String {
        let base = name.hasPrefix("mcp__") ? (name.split(separator: "__").last.map(String.init) ?? name) : name
        return base.replacingOccurrences(of: "_", with: " ").capitalized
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
