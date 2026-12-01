import SwiftData
import SwiftUI

struct ConversationView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.modelContext) private var context
    @Environment(\.horizontalSizeClass) private var hSize
    @Environment(\.devicePosture) private var posture
    let controller: ConversationController
    private var assistant: Assistant { controller.assistant }
    private var panel: AppPanelModel { controller.panel }
    @State private var showEditor = false
    @State private var showHistory = false
    @State private var showAccount = false
    @State private var showBackgroundTasks = false
    @State private var showSchedules = false
    @Query(sort: \CanvasApp.updatedAt, order: .reverse) private var canvasApps: [CanvasApp]

    private var ownApps: [CanvasApp] { canvasApps.filter { $0.ownerID == assistant.id } }

    var body: some View {
        @Bindable var panel = controller.panel
        ConversationContent(controller: controller, assistant: assistant, panel: panel,
                            showAccount: $showAccount, showBackgroundTasks: $showBackgroundTasks)
        .background {
            AudioAmbientBackground(palette: assistant.tint.palette, active: controller.phase != .idle)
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
                    controller.open(conversation)
                    showHistory = false
                }
            }
        }
        .sheet(isPresented: $showAccount) {
            NavigationStack { AccountView() }
        }
        .sheet(isPresented: $showBackgroundTasks) {
            NavigationStack { BackgroundTasksSheet(controller: controller) }
        }
        .sheet(isPresented: $showSchedules) {
            NavigationStack {
                SchedulesView(filterAssistant: assistant) { assistantID, conversationID in
                    showSchedules = false
                    if let convID = conversationID {
                        app.openConversationRequest = .init(assistantID: assistantID, conversationID: convID)
                    }
                }
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Done") { showSchedules = false }
                    }
                }
            }
        }
        .sheet(isPresented: $panel.showLibrary) {
            NavigationStack {
                AppLibraryView(owner: assistant) { canvas in
                    panel.open(canvas)
                    panel.showLibrary = false
                } onNew: {
                    panel.showLibrary = false
                    panel.newApp(owner: assistant, context: context)
                }
            }
        }
        .fullScreenCover(isPresented: $panel.isFullScreen) {
            if let document = panel.document {
                FullScreenCanvas(document: document, controller: controller)
                    .id(document.id)
            }
        }
        .onAppear {
            deliverShare()
            openRequestedConversation()
            openRequestedApp()
        }
        .onChange(of: ownApps.map(\.id), initial: true) { _, ids in panel.closeIfMissing(from: ids) }
        .onChange(of: app.pendingShares.first) { deliverShare() }
        .onChange(of: app.openAppRequest) { openRequestedApp() }
        .onChange(of: app.openConversationRequest) { openRequestedConversation() }
        .onChange(of: controller.streamingAppIDs.last) { _, id in
            // The assistant just made or changed an app: show it.
            if let id, let made = ownApps.first(where: { $0.shortID == id }), panel.openApp !== made { panel.open(made) }
        }
        .onChange(of: controller.deliveredAppEvent) { _, event in
            // A background worker finished creating or updating an app: open it unless the user has unsaved code edits.
            guard let id = event?.shortID, panel.document?.isDirty != true,
                  let made = ownApps.first(where: { $0.shortID == id }), panel.openApp !== made else { return }
            panel.open(made)
        }
    }

    /// Opens a specific conversation (and optional app) requested by a notification or background banner,
    /// and reads the update aloud in this assistant's voice when requested by a deep link.
    private func openRequestedConversation() {
        guard let request = app.openConversationRequest, request.assistantID == assistant.id else { return }
        app.openConversationRequest = nil
        if let target = assistant.conversations.first(where: { $0.id == request.conversationID }) {
            controller.open(target)
        }
        if let appShortID = request.appShortID, let made = ownApps.first(where: { $0.shortID == appShortID }) {
            panel.open(made)
        }
        if request.speakResponse {
            controller.speakResponseFromDeepLink(messageID: request.speakMessageID)
        }
    }

    /// A card in the transcript (or a launch argument) asked for one of this assistant's apps.
    private func openRequestedApp() {
        guard let request = app.openAppRequest, let target = ownApps.first(where: { $0.shortID == request }) else { return }
        app.openAppRequest = nil
        panel.open(target)
    }

    /// Sends the next shared article if it's for this assistant.
    private func deliverShare() {
        guard let share = app.pendingShares.first, share.assistantID == assistant.id,
              let article = app.takeShare(share.id) else { return }
        controller.receiveShared(article)
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .principal) {
            Menu {
                Section("Model") {
                    Text(app.modelName(for: assistant.modelId.isEmpty ? app.defaultModelId : assistant.modelId))
                }
                Button("Scheduled Tasks", systemImage: "calendar.badge.clock") { showSchedules = true }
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
            if !controller.allBackgroundTasks.isEmpty {
                BackgroundTasksToolbarButton(
                    activeCount: controller.activeBackgroundTasks.count,
                    totalCount: controller.allBackgroundTasks.count,
                    tint: assistant.tint.color
                ) { showBackgroundTasks = true }
            }
            if (hSize == .compact || posture.isSplit) && (assistant.nativeToolsEnabled || !ownApps.isEmpty) { appsMenu }
            Button("History", systemImage: "clock.arrow.circlepath") { showHistory = true }
            Button("New Conversation", systemImage: "square.and.pencil") { controller.newConversation() }
                .keyboardShortcut("n", modifiers: [.command, .shift])
        }
    }
}

extension ConversationView {
    /// iPhone: the app rail as a menu (pinned apps, all apps, new).
    fileprivate var appsMenu: some View {
        Menu {
            let pinned = ownApps.filter(\.pinned).sorted { $0.pinOrder < $1.pinOrder }
            Section(pinned.isEmpty ? "No pinned apps" : "Pinned") {
                ForEach(pinned) { canvas in
                    Button(canvas.name, systemImage: canvas.symbol) { panel.open(canvas) }
                }
            }
            Button("All Apps (\(ownApps.count))", systemImage: "square.grid.2x2") { panel.showLibrary = true }
            Button("New App", systemImage: "plus") { panel.newApp(owner: assistant, context: context) }
        } label: {
            Label("Apps", systemImage: panel.openApp == nil ? "square.grid.2x2" : "square.grid.2x2.fill")
        }
    }
}

/// The adaptive body: compact (stacked), wide (side-by-side), and Duo folded (split at hinge). With an
/// app open: beside the conversation on wide screens, in place of it on compact ones.
private struct ConversationContent: View {
    @Environment(AppModel.self) private var app
    @Environment(\.horizontalSizeClass) private var hSize
    @Environment(\.devicePosture) private var posture
    @Bindable var controller: ConversationController
    let assistant: Assistant
    @Bindable var panel: AppPanelModel
    @Binding var showAccount: Bool
    @Binding var showBackgroundTasks: Bool
    @Query private var canvasApps: [CanvasApp]

    /// Width at which the app rail shows and apps open beside the conversation.
    private static let railWidth: CGFloat = 700

    private var showsRail: Bool {
        assistant.nativeToolsEnabled || canvasApps.contains { $0.ownerID == assistant.id }
    }

    var body: some View {
        HingeSplit {
            if let document = panel.document {
                appPanel(document, layout: .compact)
            } else {
                OrbPanel(controller: controller, assistant: assistant, orbSize: 170)
            }
        } secondary: {
            VStack(spacing: 0) {
                TranscriptView(controller: controller, assistant: assistant, showAccount: $showAccount)
                ComposerBar(controller: controller, tint: assistant.tint.color,
                            onShowBackgroundTasks: { showBackgroundTasks = true })
            }
        } regular: {
            GeometryReader { outer in
                let railed = outer.size.width >= Self.railWidth && showsRail
                HStack(spacing: 0) {
                    GeometryReader { proxy in
                        if let open = panel.document {
                            if !railed {
                                appPanel(open, layout: .compact)
                            } else if panel.expanded {
                                appPanel(open, layout: .full)
                            } else {
                                HStack(spacing: 0) {
                                    chatColumn(proxy)
                                        .frame(width: min(440, max(340, proxy.size.width * 0.38)))
                                    Divider()
                                    appPanel(open, layout: .side)
                                }
                            }
                        } else if proxy.size.width > 760 && proxy.size.width > proxy.size.height * 0.9 {
                            wideLayout(proxy)
                        } else {
                            compactLayout(proxy)
                        }
                    }
                    if railed {
                        AppRail(assistant: assistant, panel: panel)
                            .transition(.move(edge: .trailing))
                    }
                }
            }
            .animation(.smooth(duration: 0.3), value: panel.openApp?.id)
            .animation(.smooth(duration: 0.3), value: panel.expanded)
        }
        .modifier(KeyboardShortcuts(controller: controller))
    }

    private func appPanel(_ document: CanvasDocument, layout: AppPanel.Layout) -> some View {
        AppPanel(document: document, panel: panel, controller: controller, layout: layout,
                 onShowBackgroundTasks: { showBackgroundTasks = true })
            .id(document.id)
            .transition(.move(edge: .trailing).combined(with: .opacity))
    }

    /// The conversation beside an open app: transcript, a small orb, the composer.
    private func chatColumn(_ proxy: GeometryProxy) -> some View {
        VStack(spacing: 0) {
            TranscriptView(controller: controller, assistant: assistant, showAccount: $showAccount)
            OrbPanel(controller: controller, assistant: assistant,
                     orbSize: min(96, proxy.size.height * 0.13), compact: true)
                .padding(.bottom, 4)
            ComposerBar(controller: controller, tint: assistant.tint.color,
                        onShowBackgroundTasks: { showBackgroundTasks = true })
        }
    }

    private func compactLayout(_ proxy: GeometryProxy) -> some View {
        VStack(spacing: 0) {
            TranscriptView(controller: controller, assistant: assistant, showAccount: $showAccount)
            OrbPanel(controller: controller, assistant: assistant,
                     orbSize: !controller.hasMessages
                        ? min(220, proxy.size.width * 0.5,
                              proxy.size.height * (app.auth.isSignedIn && app.speech.isReady ? 0.26 : 0.2))
                        : min(116, proxy.size.height * 0.16),
                     compact: true)
                .padding(.bottom, 4)
            ComposerBar(controller: controller, tint: assistant.tint.color,
                        onShowBackgroundTasks: { showBackgroundTasks = true })
        }
        .animation(.smooth, value: controller.hasMessages)
    }

    private func wideLayout(_ proxy: GeometryProxy) -> some View {
        ToolbarEdgeReader { toolbarOnTrailing in
            // Keep the orb on the side opposite a vertical toolbar (iPhone Duo), else on the trailing side.
            let orbFirst = toolbarOnTrailing
            HStack(spacing: 0) {
                if orbFirst { orbColumn(proxy) }
                VStack(spacing: 0) {
                    TranscriptView(controller: controller, assistant: assistant, showAccount: $showAccount)
                    ComposerBar(controller: controller, tint: assistant.tint.color,
                                onShowBackgroundTasks: { showBackgroundTasks = true })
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
            ReactiveOrb(controller: controller, size: orbSize)
                .padding(.top, compact ? 8 : 0)
            statusLine
            if app.showTiming, let timing = controller.lastTiming, !timing.summary.isEmpty {
                Text(timing.summary)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.tertiary)
                    .contentTransition(.numericText())
                    .accessibilityLabel("Response timing: \(timing.summary)")
            }
            if !compact { Spacer(minLength: 0) }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal)
    }

    private var statusLine: some View {
        HStack(spacing: 10) {
            if controller.phase == .listening {
                ReactiveLevelBars(tint: assistant.tint.color)
            }
            Text(controller.statusText)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.secondary)
                .contentTransition(.opacity)
            if controller.canMoveToBackground {
                Button("Run in Background", systemImage: "pip.enter") { controller.moveCurrentTurnToBackground() }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.glass)
                    .controlSize(.small)
                    .help("Continue in background so you can keep talking")
                    .accessibilityLabel("Continue in background")
            }
            if controller.isBusy {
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

/// Isolates 30 Hz audio-level updates so `ConversationView` doesn't re-evaluate its body every frame.
private struct AudioAmbientBackground: View {
    @Environment(AppModel.self) private var app
    var palette: [Color]
    var active: Bool

    var body: some View {
        AmbientBackground(palette: palette,
                          level: active ? max(app.audio.inputLevel, app.audio.outputLevel) : 0,
                          active: active)
    }
}

/// Isolates 30 Hz audio-level updates for the orb from `OrbPanel`.
struct ReactiveOrb: View {
    @Environment(AppModel.self) private var app
    let controller: ConversationController
    let size: CGFloat

    var body: some View {
        let phase = controller.phase
        let pushToTalk = app.talkMode == .pushToTalk
        OrbView(phase: phase, tint: controller.assistant.tint.color,
                inputLevel: phase == .listening ? app.audio.inputLevel : 0,
                outputLevel: (phase == .speaking || phase == .responding) ? app.audio.outputLevel : 0,
                size: size,
                action: controller.primaryAction,
                onHoldStart: controller.holdToTalkBegan,
                onHoldEnd: controller.holdToTalkEnded,
                holdDelay: pushToTalk ? 0.12 : 0.45,
                pushToTalk: pushToTalk,
                muted: app.micMuted)
    }
}

/// Isolates 30 Hz input-level updates for the listening level meter from `OrbPanel`.
private struct ReactiveLevelBars: View {
    @Environment(AppModel.self) private var app
    var tint: Color

    var body: some View {
        LevelBars(level: app.audio.inputLevel, tint: tint)
    }
}

// MARK: - Composer

struct MicrophoneMuteButton: View {
    @Environment(AppModel.self) private var app
    let controller: ConversationController

    var body: some View {
        Button {
            controller.setMicMuted(!app.micMuted)
        } label: {
            Image(systemName: app.micMuted ? "mic.slash.fill" : "mic")
                .font(.title3)
                .foregroundStyle(app.micMuted ? .red : .secondary)
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 44, height: 44)
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .circle)
        .accessibilityLabel(app.micMuted ? "Unmute microphone" : "Mute microphone")
        .help(app.micMuted ? "Unmute the microphone" : "Mute the microphone; replies keep playing")
    }
}

struct ComposerBar: View {
    @Environment(AppModel.self) private var app
    @Bindable var controller: ConversationController
    var tint: Color
    var onShowBackgroundTasks: () -> Void = {}
    @FocusState private var focused: Bool

    var body: some View {
        @Bindable var app = app
        let bgTasks = controller.barBackgroundTasks
        VStack(spacing: 8) {
            if !bgTasks.isEmpty {
                BackgroundTasksBar(
                    tasks: bgTasks,
                    tint: tint,
                    onInspect: onShowBackgroundTasks,
                    onOpenApp: { app.openAppRequest = $0 },
                    onCancel: { app.tasks.cancel($0.id) },
                    onDismiss: { app.tasks.dismissFromBar($0.id) }
                )
            }
            if !controller.queue.isEmpty { queueStrip }
            composer(app: app)
        }
        .padding(.horizontal)
        .padding(.top, 6)
        .padding(.bottom, 10)
        .animation(.smooth(duration: 0.25), value: controller.queue)
        .animation(.smooth(duration: 0.25), value: bgTasks.map(\.id))
    }

    /// Requests waiting for the current reply: tap to send now, × to drop.
    private var queueStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                Label("Up next", systemImage: "text.line.first.and.arrowtriangle.forward")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                ForEach(controller.queue) { turn in
                    HStack(spacing: 6) {
                        Button { controller.sendQueuedNow(turn.id) } label: {
                            Text(turn.text).lineLimit(1).frame(maxWidth: 220, alignment: .leading)
                        }
                        .accessibilityHint("Sends this now and stops the current reply")
                        Button("Remove", systemImage: "xmark") { controller.removeQueued(turn.id) }
                            .labelStyle(.iconOnly)
                            .foregroundStyle(.secondary)
                    }
                    .font(.footnote)
                    .buttonStyle(.plain)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .glassEffect(.regular.interactive(), in: .capsule)
                    .transition(.scale.combined(with: .opacity))
                }
            }
        }
        .scrollClipDisabled()
    }

    private func composer(app: AppModel) -> some View {
        @Bindable var app = app
        return GlassEffectContainer(spacing: 10) {
            HStack(spacing: 10) {
                Menu {
                    Picker("Talk mode", selection: $app.talkMode) {
                        ForEach(TalkMode.allCases) { mode in
                            Label(mode.title, systemImage: mode.symbol).tag(mode)
                        }
                    }
                } label: {
                    Image(systemName: app.talkMode.symbol)
                        .font(.title3)
                        .foregroundStyle(app.talkMode == .tap ? .secondary : tint)
                        .frame(width: 44, height: 44)
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: .circle)
                .accessibilityLabel("Talk mode: \(app.talkMode.title)")
                .help("Talk mode: tap to talk, hands-free, or push to talk")

                // Push to talk never opens the mic on its own, so muting only matters in the other modes.
                if app.talkMode != .pushToTalk {
                    MicrophoneMuteButton(controller: controller)
                    .transition(.scale.combined(with: .opacity))
                }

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
            .animation(.smooth(duration: 0.25), value: app.talkMode)
        }
    }
}

// MARK: - Keyboard

private struct KeyboardShortcuts: ViewModifier {
    @Environment(AppModel.self) private var app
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
                    Button("Mute / Unmute") { controller.setMicMuted(!app.micMuted) }
                        .keyboardShortcut("m", modifiers: [.command, .shift])
                }
                .opacity(0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
            .focusable()
            .focusEffectDisabled()
            .onKeyPress(.space, phases: [.down, .up]) { press in
                switch press.phase {
                case .down where controller.phase != .transcribing && !controller.isPushToTalk:
                    controller.holdToTalkBegan()
                    return .handled
                case .up where controller.isPushToTalk:
                    controller.holdToTalkEnded()
                    return .handled
                default:
                    return .ignored
                }
            }
    }
}
