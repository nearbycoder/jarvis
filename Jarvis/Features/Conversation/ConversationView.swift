import SwiftData
import SwiftUI

struct ConversationView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.modelContext) private var context
    @Environment(\.horizontalSizeClass) private var hSize
    @Environment(\.devicePosture) private var posture
    let assistant: Assistant
    @State private var controller: ConversationController?
    @State private var showEditor = false
    @State private var showHistory = false
    @State private var showAccount = false

    var body: some View {
        Group {
            if let controller {
                ConversationContent(controller: controller, assistant: assistant,
                                    showAccount: $showAccount)
            } else {
                Color.clear
            }
        }
        .background {
            AmbientBackground(palette: assistant.tint.palette,
                              level: max(app.audio.inputLevel, app.audio.outputLevel),
                              active: (controller?.phase ?? .idle) != .idle)
        }
        .navigationTitle(assistant.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { toolbar }
        .sheet(isPresented: $showEditor) {
            NavigationStack { AssistantEditorView(assistant: assistant) }
        }
        .sheet(isPresented: $showHistory) {
            NavigationStack {
                ConversationHistoryView(assistant: assistant) { conversation in
                    controller?.open(conversation)
                    showHistory = false
                }
            }
        }
        .sheet(isPresented: $showAccount) {
            NavigationStack { AccountView() }
        }
        .task(id: assistant.id) {
            controller?.deactivate()
            let c = ConversationController(assistant: assistant, app: app, context: context)
            c.activate()
            controller = c
        }
        .onDisappear { controller?.deactivate() }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .principal) {
            Menu {
                Section("Model") {
                    Text(app.modelName(for: assistant.modelId.isEmpty ? app.defaultModelId : assistant.modelId))
                }
                Button("Edit Assistant", systemImage: "slider.horizontal.3") { showEditor = true }
            } label: {
                HStack(spacing: 8) {
                    AssistantAvatar(symbol: assistant.symbol, tint: assistant.tint.color, size: 26)
                    Text(assistant.name).font(.headline)
                    Image(systemName: "chevron.down").font(.caption2.weight(.bold)).foregroundStyle(.secondary)
                }
            }
            .buttonStyle(.plain)
        }
        ToolbarItemGroup(placement: .primaryAction) {
            Button("History", systemImage: "clock.arrow.circlepath") { showHistory = true }
            Button("New Conversation", systemImage: "square.and.pencil") { controller?.newConversation() }
                .keyboardShortcut("n", modifiers: [.command, .shift])
        }
    }
}

/// The adaptive body: compact (stacked), wide (side-by-side), and Duo folded (split at hinge).
private struct ConversationContent: View {
    @Environment(AppModel.self) private var app
    @Environment(\.horizontalSizeClass) private var hSize
    @Environment(\.devicePosture) private var posture
    @Bindable var controller: ConversationController
    let assistant: Assistant
    @Binding var showAccount: Bool

    var body: some View {
        HingeSplit {
            // Duo tabletop: orb up top, conversation below.
            OrbPanel(controller: controller, assistant: assistant, orbSize: 170)
        } secondary: {
            VStack(spacing: 0) {
                TranscriptView(controller: controller, assistant: assistant, showAccount: $showAccount)
                ComposerBar(controller: controller, tint: assistant.tint.color)
            }
        } regular: {
            GeometryReader { proxy in
                if proxy.size.width > 760 && proxy.size.width > proxy.size.height * 0.9 {
                    wideLayout(proxy)
                } else {
                    compactLayout(proxy)
                }
            }
        }
        .modifier(KeyboardShortcuts(controller: controller))
    }

    private func compactLayout(_ proxy: GeometryProxy) -> some View {
        VStack(spacing: 0) {
            TranscriptView(controller: controller, assistant: assistant, showAccount: $showAccount)
            OrbPanel(controller: controller, assistant: assistant,
                     orbSize: controller.messages.isEmpty
                        ? min(220, proxy.size.width * 0.5,
                              proxy.size.height * (app.auth.isSignedIn && app.speech.isReady ? 0.26 : 0.2))
                        : min(116, proxy.size.height * 0.16),
                     compact: true)
                .padding(.bottom, 4)
            ComposerBar(controller: controller, tint: assistant.tint.color)
        }
        .animation(.smooth, value: controller.messages.isEmpty)
    }

    private func wideLayout(_ proxy: GeometryProxy) -> some View {
        ToolbarEdgeReader { toolbarOnTrailing in
            // Keep the orb on the side opposite a vertical toolbar (iPhone Duo), else on the trailing side.
            let orbFirst = toolbarOnTrailing
            HStack(spacing: 0) {
                if orbFirst { orbColumn(proxy) }
                VStack(spacing: 0) {
                    TranscriptView(controller: controller, assistant: assistant, showAccount: $showAccount)
                    ComposerBar(controller: controller, tint: assistant.tint.color)
                }
                .frame(maxWidth: 760)
                .frame(maxWidth: .infinity)
                if !orbFirst { orbColumn(proxy) }
            }
        }
    }

    private func orbColumn(_ proxy: GeometryProxy) -> some View {
        OrbPanel(controller: controller, assistant: assistant, orbSize: min(260, proxy.size.width * 0.24))
            .frame(width: min(420, proxy.size.width * 0.38))
    }
}

/// Exposes whether the toolbar is presented as a vertical bar on the trailing edge (iOS 27.1+).
struct ToolbarEdgeReader<Content: View>: View {
    @ViewBuilder var content: (Bool) -> Content
    var body: some View {
        if #available(iOS 27.1, *) {
            ToolbarEdgeReader271(content: content)
        } else {
            content(false)
        }
    }
}

@available(iOS 27.1, *)
private struct ToolbarEdgeReader271<Content: View>: View {
    @Environment(\.toolbarVerticalEdge) private var edge
    var content: (Bool) -> Content
    var body: some View { content(edge == .trailing) }
}

// MARK: - Orb panel

struct OrbPanel: View {
    @Environment(AppModel.self) private var app
    @Bindable var controller: ConversationController
    let assistant: Assistant
    var orbSize: CGFloat
    var compact = false

    var body: some View {
        VStack(spacing: compact ? 10 : 18) {
            if !compact { Spacer(minLength: 0) }
            OrbView(phase: controller.phase, tint: assistant.tint.color,
                    inputLevel: app.audio.inputLevel, outputLevel: app.audio.outputLevel,
                    size: orbSize,
                    action: controller.primaryAction,
                    onHoldStart: { controller.startListening(handsFreeLoop: false, pushToTalk: true) },
                    onHoldEnd: { controller.finishListening() })
                .padding(.top, compact ? 8 : 0)
            statusLine
            if !compact { Spacer(minLength: 0) }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal)
    }

    private var statusLine: some View {
        HStack(spacing: 10) {
            if controller.phase == .listening {
                LevelBars(level: app.audio.inputLevel, tint: assistant.tint.color)
            }
            Text(controller.isPushToTalk ? "Release to send" : controller.phase.label)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.secondary)
                .contentTransition(.opacity)
            if controller.phase != .idle {
                Button("Stop", systemImage: "stop.fill") { controller.stopEverything() }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.glass)
                    .controlSize(.small)
                    .keyboardShortcut(.escape, modifiers: [])
            }
        }
        .animation(.smooth, value: controller.phase)
        .frame(minHeight: 30)
    }
}

// MARK: - Composer

struct ComposerBar: View {
    @Environment(AppModel.self) private var app
    @Bindable var controller: ConversationController
    var tint: Color
    @FocusState private var focused: Bool

    var body: some View {
        @Bindable var app = app
        GlassEffectContainer(spacing: 10) {
            HStack(spacing: 10) {
                Button {
                    app.handsFree.toggle()
                } label: {
                    Image(systemName: app.handsFree ? "infinity.circle.fill" : "infinity.circle")
                        .font(.title3)
                        .foregroundStyle(app.handsFree ? tint : .secondary)
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: .circle)
                .accessibilityLabel(app.handsFree ? "Hands-free on" : "Hands-free off")
                .help("Hands-free: keep listening after each reply")

                HStack(spacing: 8) {
                    TextField("Message \(controller.assistant.name)", text: $controller.draft, axis: .vertical)
                        .lineLimit(1...5)
                        .focused($focused)
                        .submitLabel(.send)
                        .onSubmit { controller.sendDraft() }
                    if !controller.draft.isEmpty {
                        Button("Send", systemImage: "arrow.up") { controller.sendDraft() }
                            .labelStyle(.iconOnly)
                            .font(.headline)
                            .buttonStyle(.glassProminent)
                            .buttonBorderShape(.circle)
                            .tint(tint)
                            .keyboardShortcut(.return, modifiers: .command)
                            .transition(.scale.combined(with: .opacity))
                    }
                }
                .padding(.leading, 16)
                .padding(.trailing, 6)
                .padding(.vertical, 6)
                .frame(minHeight: 44)
                .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 22, style: .continuous))
            }
            .animation(.smooth(duration: 0.25), value: controller.draft.isEmpty)
        }
        .padding(.horizontal)
        .padding(.top, 6)
        .padding(.bottom, 10)
    }
}

// MARK: - Keyboard

private struct KeyboardShortcuts: ViewModifier {
    let controller: ConversationController
    func body(content: Content) -> some View {
        content
            .background {
                // Hidden buttons give iPad hardware-keyboard shortcuts (shown in the ⌘ overlay).
                Group {
                    Button("Talk") { controller.primaryAction() }
                        .keyboardShortcut("l", modifiers: .command)
                    Button("Stop") { controller.stopEverything() }
                        .keyboardShortcut(".", modifiers: .command)
                }
                .opacity(0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
            .focusable()
            .focusEffectDisabled()
            .onKeyPress(.space, phases: [.down, .up]) { press in
                switch press.phase {
                case .down where controller.phase == .idle:
                    controller.startListening(handsFreeLoop: false, pushToTalk: true)
                    return .handled
                case .up where controller.phase == .listening && controller.isPushToTalk:
                    controller.finishListening()
                    return .handled
                default:
                    return .ignored
                }
            }
    }
}
