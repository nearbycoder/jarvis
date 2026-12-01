import SwiftData
import SwiftUI

// MARK: - Panel state

enum CanvasMode: String, CaseIterable, Identifiable {
    case app = "App", code = "Code", split = "Split"
    var id: String { rawValue }
    var symbol: String {
        switch self {
        case .app: "play.rectangle"
        case .code: "chevron.left.forwardslash.chevron.right"
        case .split: "rectangle.split.2x1"
        }
    }
}

/// Which of an assistant's apps is open beside its conversation. One per conversation view; the
/// open app is remembered per assistant.
@MainActor
@Observable
final class AppPanelModel {
    private var storedDocument: CanvasDocument?
    var document: CanvasDocument? {
        guard let document = storedDocument, document.app.modelContext != nil, !document.app.isDeleted,
              document.app.ownerID == assistantID else { return nil }
        return document
    }
    var openApp: CanvasApp? { document?.app }
    var isFullScreen = false
    var mode: CanvasMode = DemoContent.argument("-JarvisAppMode").flatMap(CanvasMode.init(rawValue:)) ?? .app
    /// Wide layouts: hide the conversation and give the app the whole width (enables Split).
    var expanded = false
    var showLibrary = false
    private var assistantID: UUID?
    @ObservationIgnored var onDocumentChanged: ((CanvasDocument?) -> Void)? {
        didSet { onDocumentChanged?(document) }
    }

    private var defaultsKey: String? { assistantID.map { "openApp.\($0.uuidString)" } }

    func attach(to assistantID: UUID, context: ModelContext) {
        self.assistantID = assistantID
        guard openApp == nil, let key = defaultsKey, let shortID = UserDefaults.standard.string(forKey: key) else { return }
        let match = (try? context.fetch(FetchDescriptor<CanvasApp>(predicate: #Predicate { $0.shortID == shortID })))?.first
        if let match, match.ownerID == assistantID { open(match) }
    }

    func open(_ app: CanvasApp) {
        guard app.ownerID == assistantID else { return }
        if storedDocument?.id != app.id {
            storedDocument?.cancelPendingAutoHandoff()
            let doc = CanvasDocument(app: app)
            storedDocument = doc
            onDocumentChanged?(doc)
        }
        if let defaultsKey { UserDefaults.standard.set(app.shortID, forKey: defaultsKey) }
    }

    func close() {
        isFullScreen = false
        storedDocument?.cancelPendingAutoHandoff()
        storedDocument = nil
        expanded = false
        onDocumentChanged?(nil)
        if let defaultsKey { UserDefaults.standard.removeObject(forKey: defaultsKey) }
    }

    func closeIfMissing(from ownedAppIDs: [UUID]) {
        if let id = storedDocument?.id, !ownedAppIDs.contains(id) { close() }
    }

    /// Tapping the open app on the rail closes it; any other opens it.
    func toggle(_ app: CanvasApp) {
        if openApp === app { close() } else { open(app) }
    }

    func newApp(owner: Assistant, context: ModelContext) {
        let app = CanvasApp(name: "New App", symbol: "sparkles", tint: owner.tint, html: CanvasTemplates.blank,
                            creatorAssistantID: owner.id)
        context.insert(app)
        try? context.save()
        mode = .app
        open(app)
    }
}

/// The app being shown: the saved HTML, your unsaved edit (`draft`), what the preview runs, and any
/// JavaScript errors.
@MainActor
@Observable
final class CanvasDocument {
    let id: UUID
    let shortID: String
    let app: CanvasApp
    let webSession = CanvasWebView.Coordinator()
    var draft: String { didSet { if draft != oldValue { schedulePreview() } } }
    private(set) var preview: String
    var errors: [String] = [] { didSet { CanvasErrorLog.shared.set(errors, for: shortID) } }
    var reloadToken = 0

    // MARK: Back-and-forth WebMCP turn state

    /// True once the assistant interacts with this app via WebMCP or the app signals turn-based play.
    private(set) var isAgentCollaborating = false
    /// User explicitly enabled Back-and-Forth turn controls for this open app.
    var turnModeEnabled = false
    /// Automatically hand the turn to the assistant shortly after a user move settles.
    private(set) var autoHandoff = false
    /// Latest trusted user interaction detected inside the web canvas.
    private(set) var latestUserActivity: CanvasUserActivity?
    /// True when the user has interacted since the last turn handoff / agent move.
    private(set) var hasPendingUserMove = false
    /// Dismisses the floating move prompt for the current interaction until the user interacts again.
    private(set) var promptDismissedForCurrentMove = false
    /// True while the brief settle countdown is running before an automatic turn handoff.
    private(set) var autoHandoffPending = false
    /// Timestamp of the last WebMCP tool call executed by the assistant on this app.
    private(set) var lastAgentToolDate: Date?

    @ObservationIgnored var onAutoTurnTrigger: (@MainActor () -> Void)?
    @ObservationIgnored private var autoHandoffTask: Task<Void, Never>?
    private var previewTask: Task<Void, Never>?
    private var savedHTML: String

    init(app: CanvasApp) {
        self.app = app
        id = app.id
        shortID = app.shortID
        draft = app.html
        preview = app.html
        savedHTML = app.html
        CanvasErrorLog.shared.set([], for: app.shortID)
    }

    var isDirty: Bool { draft != app.html }
    var isTurnUIActive: Bool { isAgentCollaborating || turnModeEnabled || autoHandoff }

    func recordUserActivity(_ activity: CanvasUserActivity) {
        latestUserActivity = activity
        hasPendingUserMove = true
        promptDismissedForCurrentMove = false
        if activity.explicit { isAgentCollaborating = true }
        if autoHandoff {
            scheduleAutoHandoff(delay: activity.explicit ? .milliseconds(350) : .milliseconds(1200))
        }
    }

    func applyTurnModeHint(_ enabled: Bool) {
        if enabled {
            isAgentCollaborating = true
            turnModeEnabled = true
        } else {
            turnModeEnabled = false
            setAutoHandoff(false)
        }
    }

    func noteAgentConnected() {
        isAgentCollaborating = true
    }

    func noteAgentToolUsed(name: String) {
        isAgentCollaborating = true
        lastAgentToolDate = Date()
        if !Self.isReadOnlyWebTool(name) {
            hasPendingUserMove = false
            promptDismissedForCurrentMove = false
            cancelPendingAutoHandoff()
        }
    }

    func setTurnModeEnabled(_ enabled: Bool) {
        turnModeEnabled = enabled
        if enabled {
            isAgentCollaborating = true
            promptDismissedForCurrentMove = false
        } else {
            setAutoHandoff(false)
        }
    }

    func setAutoHandoff(_ enabled: Bool) {
        autoHandoff = enabled
        if enabled {
            turnModeEnabled = true
            isAgentCollaborating = true
            promptDismissedForCurrentMove = false
            if hasPendingUserMove {
                scheduleAutoHandoff(delay: .milliseconds(900))
            }
        } else {
            cancelPendingAutoHandoff()
        }
    }

    func markTurnHandedOff() {
        cancelPendingAutoHandoff()
        hasPendingUserMove = false
        promptDismissedForCurrentMove = false
    }

    func markTurnSentByConversation() {
        cancelPendingAutoHandoff()
        hasPendingUserMove = false
        promptDismissedForCurrentMove = false
    }

    func dismissMovePrompt() {
        cancelPendingAutoHandoff()
        promptDismissedForCurrentMove = true
    }

    func cancelPendingAutoHandoff() {
        autoHandoffTask?.cancel()
        autoHandoffTask = nil
        autoHandoffPending = false
    }

    private func scheduleAutoHandoff(delay: Duration) {
        autoHandoffTask?.cancel()
        autoHandoffPending = true
        autoHandoffTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self, self.autoHandoff, self.hasPendingUserMove else {
                self?.autoHandoffPending = false
                return
            }
            self.autoHandoffPending = false
            self.onAutoTurnTrigger?()
        }
    }

    /// Summary appended to `AppAskBar.requestContext` so the assistant knows whether the user
    /// actually made a move / tapped in the app since the assistant's last action.
    func liveActivityContextNote(now: Date = Date()) -> String? {
        if hasPendingUserMove, let activity = latestUserActivity {
            let ago = max(0, Int(now.timeIntervalSince(activity.timestamp)))
            let when = ago <= 1 ? "just now" : "\(ago)s ago"
            return "[Live app activity: User interacted with \"\(app.name)\" \(when) — \(activity.summary). They have likely made a move or change since your last action; inspect the live app state via WebMCP before responding.]"
        }
        if lastAgentToolDate != nil {
            return "[Live app activity: No user tap or input has been detected in \"\(app.name)\" since your last action. If you are taking turns in a game, inspect the live state and ask or confirm whether the user has finished their move before moving again.]"
        }
        if let activity = latestUserActivity {
            let ago = max(0, Int(now.timeIntervalSince(activity.timestamp)))
            if ago <= 120 {
                let when = ago <= 1 ? "just now" : "\(ago)s ago"
                return "[Live app activity: Latest user interaction in \"\(app.name)\" was \(when) — \(activity.summary).]"
            }
        }
        return nil
    }

    private static func isReadOnlyWebTool(_ name: String) -> Bool {
        if ["jarvis_inspect", "jarvis_read_state", "jarvis_user_activity"].contains(name) { return true }
        let lower = name.lowercased()
        let prefixes = ["get", "read", "list", "inspect", "check", "status", "state", "board"]
        return prefixes.contains { lower == $0 || lower.hasPrefix($0 + "_") }
    }

    /// The assistant (or a restore) changed the app: show it, unless you're mid-edit.
    func syncFromStore() {
        guard app.html != savedHTML else { return }
        if draft == savedHTML {
            draft = app.html
            previewTask?.cancel()
            preview = app.html
        }
        savedHTML = app.html
        errors = []
    }

    func save(in context: ModelContext) {
        app.commit(html: draft, note: "Edited by hand", context: context)
        try? context.save()
        savedHTML = app.html
    }

    func discard() {
        draft = app.html
        previewTask?.cancel()
        preview = app.html
    }

    func reload() {
        errors = []
        reloadToken += 1
    }

    func report(_ message: String) {
        if !errors.contains(message) { errors = Array((errors + [message]).suffix(5)) }
    }

    private func schedulePreview() {
        previewTask?.cancel()
        previewTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled, let self else { return }
            preview = draft
            errors = []
        }
    }
}

// MARK: - Panel

/// An app beside (or instead of) the conversation: run it, read and edit its HTML, switch between the
/// assistant's apps. Requests typed or spoken in the conversation carry the open app as context.
struct AppPanel: View {
    enum Layout { case side, full, compact }

    @Environment(\.modelContext) private var context
    @Environment(\.devicePosture) private var posture
    @Query(sort: \Assistant.sortOrder) private var assistants: [Assistant]
    @Bindable var document: CanvasDocument
    private var app: CanvasApp { document.app }
    @Bindable var panel: AppPanelModel
    let controller: ConversationController
    var layout: Layout
    var onShowBackgroundTasks: () -> Void = {}

    @State private var showDetails = false
    @State private var showVersions = false
    @State private var confirmDelete = false
    @State private var pinConflict: PinConflict?

    private var modes: [CanvasMode] { layout == .full ? CanvasMode.allCases : [.app, .code] }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().opacity(0.5)
            stageWithBottomBar
        }
        .background(Color(.systemBackground))
        .onChange(of: app.html, initial: true) { document.syncFromStore() }
        .onChange(of: layout, initial: true) { _, new in
            if new != .full, panel.mode == .split { panel.mode = .code }
        }
        .sheet(isPresented: $showDetails) { NavigationStack { CanvasAppDetailsEditor(app: app) } }
        .sheet(isPresented: $showVersions) { NavigationStack { CanvasVersionsView(app: app) } }
        .pinConflictDialog($pinConflict)
        .confirmationDialog("Delete \(app.name)?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete App", role: .destructive) {
                panel.close()
                context.delete(app)
                try? context.save()
            }
        } message: {
            Text("The app, its saved versions and its data are removed.")
        }
    }

    // MARK: Header

    @ViewBuilder
    private var header: some View {
        HStack(spacing: 8) {
            if layout == .compact {
                Button("Close App", systemImage: "chevron.down") { panel.close() }
                    .labelStyle(.iconOnly)
                    .font(.body.weight(.semibold))
                    .frame(width: 36, height: 36)
                    .keyboardShortcut(.escape, modifiers: [])
                ScrollView(.horizontal) {
                    AppSwitcherStrip(owner: app.ownerID, panel: panel, iconSize: 30)
                }
                .scrollIndicators(.hidden)
            } else {
                actionsMenu {
                    HStack(spacing: 8) {
                        CanvasAppIcon(symbol: app.symbol, tint: app.tint.color, size: 28)
                        Text(app.name).font(.headline).lineLimit(1)
                        Image(systemName: "chevron.down").font(.caption2.weight(.bold)).foregroundStyle(.secondary)
                    }
                    .contentShape(.rect)
                }
            }
            Spacer(minLength: 4)
            Picker("View", selection: $panel.mode) {
                ForEach(modes) { mode in
                    if layout == .compact {
                        Image(systemName: mode.symbol).accessibilityLabel(mode.rawValue).tag(mode)
                    } else {
                        Text(mode.rawValue).tag(mode)
                    }
                }
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: layout == .compact ? 96 : 220)
            Button("Full Screen", systemImage: "arrow.up.left.and.arrow.down.right") { panel.isFullScreen = true }
                .labelStyle(.iconOnly)
                .frame(minWidth: 36, minHeight: 36)
                .accessibilityIdentifier("canvas.fullScreen")
                .help("Run this app full screen")
            if document.isDirty {
                Button("Discard", systemImage: "arrow.uturn.backward") { document.discard() }
                    .labelStyle(.iconOnly)
                Button("Save") { document.save(in: context) }
                    .buttonStyle(.glassProminent)
                    .tint(app.tint.color)
                    .keyboardShortcut("s", modifiers: .command)
            } else if layout == .compact {
                actionsMenu {
                    Image(systemName: "ellipsis").frame(width: 36, height: 36).contentShape(.rect)
                }
            } else {
                Button(app.pinned ? "Unpin" : "Pin to Rail", systemImage: app.pinned ? "pin.slash" : "pin") { togglePin() }
                    .labelStyle(.iconOnly)
                    .help(app.pinned ? "Unpin from the app rail" : "Pin to the app rail")
                Button(panel.expanded ? "Show Conversation" : "Hide Conversation",
                       systemImage: "sidebar.left") {
                    panel.expanded.toggle()
                }
                .labelStyle(.iconOnly)
                .help(panel.expanded ? "Show the conversation again" : "Give the app the whole width")
                Button("Close App", systemImage: "xmark") { panel.close() }
                    .labelStyle(.iconOnly)
                    .keyboardShortcut(.escape, modifiers: [])
            }
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .animation(.smooth(duration: 0.2), value: document.isDirty)
    }

    private func actionsMenu(@ViewBuilder label: () -> some View) -> some View {
        Menu {
            if layout == .compact {
                Button(app.pinned ? "Unpin from Rail" : "Pin to Rail", systemImage: app.pinned ? "pin.slash" : "pin") { togglePin() }
                Button("All Apps", systemImage: "square.grid.2x2") { panel.showLibrary = true }
            }
            Button("Reload", systemImage: "arrow.clockwise") { document.reload() }
                .keyboardShortcut("r", modifiers: .command)
            Button(document.turnModeEnabled ? "Hide Turn Controls" : "Back-and-Forth Turns",
                   systemImage: "arrow.left.arrow.right") {
                document.setTurnModeEnabled(!document.turnModeEnabled)
            }
            Button("Name & Icon", systemImage: "pencil") { showDetails = true }
            Button("Versions (\(app.version))", systemImage: "clock.arrow.circlepath") { showVersions = true }
            Button("Duplicate", systemImage: "plus.square.on.square") { duplicate() }
            ShareLink(item: CanvasExport(name: app.name, html: app.html), preview: SharePreview(app.name)) {
                Label("Export HTML", systemImage: "square.and.arrow.up")
            }
            let others = assistants.filter { $0.id != app.ownerID }
            if !others.isEmpty {
                Menu("Move to", systemImage: "arrow.right.square") {
                    ForEach(others) { other in
                        Button(other.name, systemImage: other.symbol) { move(to: other) }
                    }
                }
            }
            Divider()
            Button("Delete", systemImage: "trash", role: .destructive) { confirmDelete = true }
        } label: {
            label()
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .accessibilityLabel("\(app.name) actions")
    }

    // MARK: Bottom

    @ViewBuilder
    private var stageWithBottomBar: some View {
        if panel.mode == .app {
            // Overlay chat, replies, and turn prompts on top of the live web app so responses never shift the page.
            CanvasStage(document: document, mode: panel.mode)
                .ignoresSafeArea(.keyboard)
                .overlay(alignment: .bottom) { bottomBar }
        } else {
            CanvasStage(document: document, mode: panel.mode)
                .safeAreaInset(edge: .bottom, spacing: 0) { bottomBar }
        }
    }

    @ViewBuilder
    private var bottomBar: some View {
        let showsAsk = layout != .side && !posture.isSplit
        let showsTurn = TurnHandoffBanner.shouldShow(document: document, controller: controller)
        if !document.errors.isEmpty || showsAsk || showsTurn {
            VStack(spacing: 8) {
                if showsTurn {
                    TurnHandoffBanner(document: document, controller: controller)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
                if !document.errors.isEmpty { errorStrip }
                if showsAsk { AppAskBar(controller: controller, app: app, onShowBackgroundTasks: onShowBackgroundTasks) }
            }
            .padding(.horizontal)
            .padding(.bottom, 8)
            .animation(.smooth(duration: 0.25), value: showsTurn)
        }
    }

    private var errorStrip: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            Text(document.errors.last ?? "").font(.caption).lineLimit(2)
            Spacer(minLength: 0)
            if document.errors.count > 1 {
                Text("+\(document.errors.count - 1)").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
            }
            Button("Fix", systemImage: "wand.and.stars") {
                controller.send("Fix the error in this app.")
            }
            .font(.caption.weight(.semibold))
            .buttonStyle(.glass)
            .controlSize(.small)
            Button("Dismiss", systemImage: "xmark") { document.errors = [] }
                .labelStyle(.iconOnly)
                .font(.caption)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .glassEffect(.regular, in: .rect(cornerRadius: 14, style: .continuous))
    }

    // MARK: Actions

    private func togglePin() {
        if app.pinned {
            app.pinned = false
        } else if let full = app.pin(in: context) {
            pinConflict = PinConflict(app: app, pinned: full)
            return
        }
        try? context.save()
    }

    private func duplicate() {
        let copy = CanvasApp(name: app.name + " Copy", summary: app.summary, symbol: app.symbol, tint: app.tint, html: app.html,
                             creatorAssistantID: app.ownerID)
        context.insert(copy)
        try? context.save()
        panel.open(copy)
    }

    private func move(to assistant: Assistant) {
        app.ownerID = assistant.id
        app.pinned = false
        app.updatedAt = Date()
        try? context.save()
        panel.close()
    }
}

/// The running app, its code, or both side by side (wide panels only).
struct CanvasStage: View {
    @Bindable var document: CanvasDocument
    var mode: CanvasMode

    var body: some View {
        GeometryReader { proxy in
            switch mode == .split && proxy.size.width < 700 ? .code : mode {
            case .app: runner
            case .code: editor
            case .split:
                HStack(spacing: 0) {
                    editor.frame(width: proxy.size.width * 0.45)
                    Divider()
                    runner
                }
            }
        }
    }

    private var editor: some View {
        CodeEditor(text: $document.draft).background(Color(.secondarySystemBackground))
    }

    private var runner: some View {
        CanvasRunner(document: document)
            .ignoresSafeArea(edges: .bottom)
    }
}

/// Screen corner for the draggable floating controls in `FullScreenCanvas`.
enum FloatingCorner: String, CaseIterable, Sendable {
    case topLeading, topTrailing, bottomLeading, bottomTrailing

    var label: String {
        switch self {
        case .topLeading: "Top Left"
        case .topTrailing: "Top Right"
        case .bottomLeading: "Bottom Left"
        case .bottomTrailing: "Bottom Right"
        }
    }

    var isLeading: Bool { self == .topLeading || self == .bottomLeading }
    var isTop: Bool { self == .topLeading || self == .topTrailing }

    static func nearest(to point: CGPoint, in size: CGSize) -> FloatingCorner {
        let leading = point.x < size.width / 2
        let top = point.y < size.height / 2
        switch (leading, top) {
        case (true, true): return .topLeading
        case (false, true): return .topTrailing
        case (true, false): return .bottomLeading
        case (false, false): return .bottomTrailing
        }
    }

    func center(in size: CGSize, dockSize: CGSize, edgePadding: CGFloat = 14, bottomClearance: CGFloat = 0) -> CGPoint {
        let halfW = dockSize.width / 2
        let halfH = dockSize.height / 2
        let minX = min(size.width / 2, edgePadding + halfW)
        let maxX = max(size.width / 2, size.width - edgePadding - halfW)
        let minY = min(size.height / 2, edgePadding + halfH)
        let maxY = max(minY, size.height - edgePadding - bottomClearance - halfH)
        return CGPoint(
            x: isLeading ? minX : maxX,
            y: isTop ? minY : maxY
        )
    }
}

struct FullScreenCanvas: View {
    let document: CanvasDocument
    let controller: ConversationController
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        if #available(iOS 27.1, *) {
            adaptiveCanvas
        } else {
            floatingCanvas
        }
    }

    @available(iOS 27.1, *)
    private var adaptiveCanvas: some View {
        NativeCanvasToolbar(canvas: self)
    }

    @available(iOS 27.1, *)
    private struct NativeCanvasToolbar: View {
        @Environment(\.toolbarVerticalEdge) private var edge
        let canvas: FullScreenCanvas

        var body: some View {
            // Only iPhone Duo uses the dedicated vertical edge toolbar; iPad and standard screens
            // render full-bleed with draggable corner-to-corner floating controls.
            if edge != nil {
                NavigationStack {
                    canvas.runner
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItemGroup(placement: .primaryAction) { canvas.controls }
                                .axisBehavior(.verticalPreferred)
                        }
                }
            } else {
                canvas.floatingCanvas
            }
        }
    }

    private var hasBottomOverlay: Bool {
        controller.hasLiveReply || TurnHandoffBanner.shouldShow(document: document, controller: controller)
    }

    private var floatingCanvas: some View {
        ZStack {
            runner
            FloatingCanvasControls(
                document: document,
                controller: controller,
                bottomOverlayVisible: hasBottomOverlay,
                onDismiss: { dismiss() }
            )
        }
        .background(Color(.systemBackground).ignoresSafeArea())
    }

    private var runner: some View {
        ZStack {
            CanvasRunner(document: document, fullScreen: true)
                .ignoresSafeArea(edges: .bottom)
        }
        .overlay(alignment: .bottom) {
            bottomOverlay
        }
    }

    @ViewBuilder
    private var bottomOverlay: some View {
        let showsReply = controller.hasLiveReply
        let showsTurn = TurnHandoffBanner.shouldShow(document: document, controller: controller)
        if showsReply || showsTurn {
            VStack(spacing: 8) {
                if showsTurn {
                    TurnHandoffBanner(document: document, controller: controller)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
                if showsReply {
                    LiveReplyCaption(controller: controller)
                        .font(.subheadline)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .glassEffect(.regular, in: .capsule)
                        .allowsHitTesting(false)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .frame(maxWidth: 580)
            .padding(.horizontal, 16)
            .padding(.bottom, 12)
            .animation(.smooth(duration: 0.25), value: showsReply)
            .animation(.smooth(duration: 0.25), value: showsTurn)
        }
    }

    @ViewBuilder
    private var controls: some View {
        ReactiveOrb(controller: controller, size: 44)
            .accessibilityLabel("Talk to \(controller.assistant.name)")
            .accessibilityValue(controller.statusText)
            .accessibilityIdentifier("canvas.voice")
        MicrophoneMuteButton(controller: controller)
            .accessibilityIdentifier("canvas.mute")
        CanvasTurnMenuButton(document: document, controller: controller)
            .accessibilityIdentifier("canvas.turn")
        Button { dismiss() } label: {
            Image(systemName: "arrow.down.right.and.arrow.up.left")
                .frame(width: 44, height: 44)
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .circle)
        .accessibilityLabel("Exit Full Screen")
        .keyboardShortcut(.escape, modifiers: [])
        .accessibilityIdentifier("canvas.exitFullScreen")
    }
}

/// Draggable corner-to-corner floating control dock overlaid on full-screen canvas apps (iPad & non-Duo).
private struct FloatingCanvasControls: View {
    let document: CanvasDocument
    let controller: ConversationController
    var bottomOverlayVisible: Bool
    var onDismiss: () -> Void

    @AppStorage("canvas.floatingCorner") private var cornerRaw = FloatingCorner.topTrailing.rawValue
    @State private var dockSize: CGSize = CGSize(width: 58, height: 224)
    @State private var dragOffset: CGSize = .zero
    @State private var isDragging = false
    @State private var dragTargetCorner: FloatingCorner?

    private var corner: FloatingCorner {
        FloatingCorner(rawValue: cornerRaw) ?? .topTrailing
    }

    var body: some View {
        GeometryReader { proxy in
            let bottomClearance: CGFloat = bottomOverlayVisible ? 74 : 0
            let snapped = corner.center(in: proxy.size, dockSize: dockSize, edgePadding: 14, bottomClearance: bottomClearance)
            let rawCenter = CGPoint(x: snapped.x + dragOffset.width, y: snapped.y + dragOffset.height)
            let clampedCenter = clamped(rawCenter, in: proxy.size)

            ZStack(alignment: .topLeading) {
                if isDragging {
                    ForEach(FloatingCorner.allCases, id: \.self) { candidate in
                        let isTargeted = dragTargetCorner == candidate
                        let targetCenter = candidate.center(in: proxy.size, dockSize: dockSize, edgePadding: 14, bottomClearance: bottomClearance)
                        RoundedRectangle(cornerRadius: 28, style: .continuous)
                            .fill(isTargeted ? controller.assistant.tint.color.opacity(0.18) : Color.secondary.opacity(0.06))
                            .overlay {
                                RoundedRectangle(cornerRadius: 28, style: .continuous)
                                    .strokeBorder(
                                        isTargeted ? controller.assistant.tint.color.opacity(0.75) : Color.secondary.opacity(0.32),
                                        style: StrokeStyle(lineWidth: isTargeted ? 2 : 1.25, dash: [6, 5])
                                    )
                            }
                            .frame(width: dockSize.width, height: dockSize.height)
                            .offset(x: targetCenter.x - dockSize.width / 2, y: targetCenter.y - dockSize.height / 2)
                            .allowsHitTesting(false)
                            .transition(.opacity)
                    }
                }

                dock
                    .onGeometryChange(for: CGSize.self) { $0.size } action: { newSize in
                        if newSize.width > 10, newSize.height > 10 { dockSize = newSize }
                    }
                    .scaleEffect(isDragging ? 1.04 : 1)
                    .shadow(color: .black.opacity(isDragging ? 0.28 : 0.14), radius: isDragging ? 16 : 8, y: isDragging ? 8 : 4)
                    .highPriorityGesture(
                        DragGesture(minimumDistance: 14, coordinateSpace: .named("floatingCanvasSpace"))
                            .onChanged { value in
                                guard !controller.isPushToTalk else { return }
                                if !isDragging {
                                    withAnimation(.smooth(duration: 0.15)) { isDragging = true }
                                }
                                dragOffset = value.translation
                                let projected = CGPoint(
                                    x: snapped.x + value.predictedEndTranslation.width,
                                    y: snapped.y + value.predictedEndTranslation.height
                                )
                                dragTargetCorner = FloatingCorner.nearest(to: projected, in: proxy.size)
                            }
                            .onEnded { value in
                                guard isDragging else { return }
                                let projected = CGPoint(
                                    x: snapped.x + value.predictedEndTranslation.width,
                                    y: snapped.y + value.predictedEndTranslation.height
                                )
                                let target = FloatingCorner.nearest(to: projected, in: proxy.size)
                                withAnimation(.spring(response: 0.36, dampingFraction: 0.82)) {
                                    cornerRaw = target.rawValue
                                    dragOffset = .zero
                                    isDragging = false
                                    dragTargetCorner = nil
                                }
                            }
                    )
                    .offset(x: clampedCenter.x - dockSize.width / 2, y: clampedCenter.y - dockSize.height / 2)
                    .animation(.spring(response: 0.36, dampingFraction: 0.82), value: bottomOverlayVisible)
                    .sensoryFeedback(.impact(weight: .light), trigger: cornerRaw)
            }
            .frame(width: proxy.size.width, height: proxy.size.height, alignment: .topLeading)
            .coordinateSpace(name: "floatingCanvasSpace")
        }
    }

    private var dock: some View {
        GlassEffectContainer(spacing: 8) {
            VStack(spacing: 8) {
                Capsule()
                    .fill(Color.secondary.opacity(isDragging ? 0.8 : 0.45))
                    .frame(width: 24, height: 4)
                    .padding(.top, 2)
                    .accessibilityHidden(true)

                ReactiveOrb(controller: controller, size: 44)
                    .accessibilityLabel("Talk to \(controller.assistant.name)")
                    .accessibilityValue(controller.statusText)
                    .accessibilityIdentifier("canvas.voice")

                MicrophoneMuteButton(controller: controller)
                    .accessibilityIdentifier("canvas.mute")

                CanvasTurnMenuButton(document: document, controller: controller)
                    .accessibilityIdentifier("canvas.turn")

                Button(action: onDismiss) {
                    Image(systemName: "arrow.down.right.and.arrow.up.left")
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: .circle)
                .accessibilityLabel("Exit Full Screen")
                .keyboardShortcut(.escape, modifiers: [])
                .accessibilityIdentifier("canvas.exitFullScreen")
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 8)
            .background(.ultraThinMaterial.opacity(0.65), in: RoundedRectangle(cornerRadius: 29, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 29, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.75)
            }
            .contentShape(RoundedRectangle(cornerRadius: 29, style: .continuous))
            .accessibilityElement(children: .contain)
            .accessibilityAction(named: "Move to Top Left") { cornerRaw = FloatingCorner.topLeading.rawValue }
            .accessibilityAction(named: "Move to Top Right") { cornerRaw = FloatingCorner.topTrailing.rawValue }
            .accessibilityAction(named: "Move to Bottom Left") { cornerRaw = FloatingCorner.bottomLeading.rawValue }
            .accessibilityAction(named: "Move to Bottom Right") { cornerRaw = FloatingCorner.bottomTrailing.rawValue }
        }
    }

    private func clamped(_ point: CGPoint, in size: CGSize) -> CGPoint {
        let halfW = dockSize.width / 2 + 8
        let halfH = dockSize.height / 2 + 8
        let minX = min(size.width / 2, halfW)
        let maxX = max(size.width / 2, size.width - halfW)
        let minY = min(size.height / 2, halfH)
        let maxY = max(size.height / 2, size.height - halfH)
        return CGPoint(
            x: min(max(point.x, minX), maxX),
            y: min(max(point.y, minY), maxY)
        )
    }
}

/// Compact menu button to trigger or configure back-and-forth turns with the agent on the open app.
struct CanvasTurnMenuButton: View {
    let document: CanvasDocument
    let controller: ConversationController

    private var isHighlighted: Bool {
        document.autoHandoff || document.turnModeEnabled || document.hasPendingUserMove
    }

    var body: some View {
        Menu {
            Button {
                controller.sendCanvasTurnHandoff(for: document)
            } label: {
                Label("Send \"Your Turn\" Now", systemImage: "paperplane.fill")
            }
            Divider()
            Button {
                document.setAutoHandoff(!document.autoHandoff)
            } label: {
                Label(
                    document.autoHandoff ? "Auto Back-and-Forth: On" : "Auto Back-and-Forth",
                    systemImage: document.autoHandoff ? "checkmark.circle.fill" : "bolt.horizontal"
                )
            }
            Button {
                document.setTurnModeEnabled(!document.turnModeEnabled)
            } label: {
                Label(
                    document.turnModeEnabled ? "Hide Turn Bar" : "Show Turn Bar",
                    systemImage: "arrow.left.arrow.right"
                )
            }
        } label: {
            ZStack(alignment: .topTrailing) {
                Image(systemName: document.autoHandoff ? "bolt.horizontal.fill" : "arrow.left.arrow.right")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(isHighlighted ? controller.assistant.tint.color : .secondary)
                    .frame(width: 44, height: 44)
                if document.hasPendingUserMove {
                    Circle()
                        .fill(controller.assistant.tint.color)
                        .frame(width: 9, height: 9)
                        .offset(x: -7, y: 7)
                }
            }
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .circle)
        .accessibilityLabel("Back-and-forth turns")
        .help("Hand off your move to \(controller.assistant.name) or toggle auto back-and-forth")
    }
}

/// Floating turn-handoff pill that prompts when a user makes a move in a collaborative/game WebMCP app.
struct TurnHandoffBanner: View {
    let document: CanvasDocument
    let controller: ConversationController

    static func shouldShow(document: CanvasDocument, controller: ConversationController) -> Bool {
        let agentBusy = [.thinking, .responding, .speaking, .transcribing].contains(controller.phase)
        guard !agentBusy else { return false }
        if document.autoHandoffPending { return true }
        if document.isTurnUIActive && document.hasPendingUserMove && !document.promptDismissedForCurrentMove { return true }
        return document.turnModeEnabled || document.autoHandoff
    }

    private var tint: Color { controller.assistant.tint.color }

    var body: some View {
        HStack(spacing: 8) {
            if document.autoHandoffPending {
                Image(systemName: "bolt.horizontal.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(tint)
                Text("Sending move…")
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                Spacer(minLength: 4)
                Button("Send") { controller.sendCanvasTurnHandoff(for: document) }
                    .font(.caption.weight(.semibold))
                    .buttonStyle(.glassProminent)
                    .tint(tint)
                    .controlSize(.small)
                Button("Wait") { document.cancelPendingAutoHandoff() }
                    .font(.caption.weight(.medium))
                    .buttonStyle(.glass)
                    .controlSize(.small)
            } else if document.hasPendingUserMove && !document.promptDismissedForCurrentMove {
                Image(systemName: "hand.tap.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(tint)
                Text("Done with your move?")
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                Spacer(minLength: 4)
                Button("Your Turn") { controller.sendCanvasTurnHandoff(for: document) }
                    .font(.caption.weight(.semibold))
                    .buttonStyle(.glassProminent)
                    .tint(tint)
                    .controlSize(.small)
                Button {
                    document.setAutoHandoff(!document.autoHandoff)
                } label: {
                    Label("Auto", systemImage: document.autoHandoff ? "bolt.fill" : "bolt")
                        .labelStyle(.titleAndIcon)
                        .font(.caption.weight(.medium))
                }
                .buttonStyle(.glass)
                .tint(document.autoHandoff ? tint : nil)
                .controlSize(.small)
                Button("Dismiss", systemImage: "xmark") { document.dismissMovePrompt() }
                    .labelStyle(.iconOnly)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(4)
            } else if document.autoHandoff {
                Image(systemName: "bolt.horizontal.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(tint)
                Text("Auto-turn on · tap to move")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Button("Your Turn") { controller.sendCanvasTurnHandoff(for: document) }
                    .font(.caption.weight(.semibold))
                    .buttonStyle(.glass)
                    .controlSize(.small)
                Button("Pause") { document.setAutoHandoff(false) }
                    .font(.caption.weight(.medium))
                    .buttonStyle(.glass)
                    .controlSize(.small)
            } else {
                Image(systemName: "arrow.left.arrow.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(tint)
                Text("Back-and-forth")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Button("Your Turn") { controller.sendCanvasTurnHandoff(for: document) }
                    .font(.caption.weight(.semibold))
                    .buttonStyle(.glassProminent)
                    .tint(tint)
                    .controlSize(.small)
                Button {
                    document.setAutoHandoff(true)
                } label: {
                    Label("Auto", systemImage: "bolt")
                        .font(.caption.weight(.medium))
                }
                .buttonStyle(.glass)
                .controlSize(.small)
                Button("Hide", systemImage: "xmark") { document.setTurnModeEnabled(false) }
                    .labelStyle(.iconOnly)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(4)
            }
        }
        .padding(.leading, 14)
        .padding(.trailing, 8)
        .padding(.vertical, 7)
        .glassEffect(.regular.interactive(), in: .capsule)
        .accessibilityIdentifier("canvas.turnBanner")
    }
}

private struct CanvasRunner: View {
    let document: CanvasDocument
    var fullScreen = false

    var body: some View {
        CanvasWebView(
            html: document.preview,
            appID: document.shortID,
            reloadToken: document.reloadToken,
            session: document.webSession,
            fullScreen: fullScreen,
            onError: { [weak document] message in document?.report(message) },
            onActivity: { [weak document] activity in document?.recordUserActivity(activity) },
            onTurnModeHint: { [weak document] enabled in document?.applyTurnModeHint(enabled) }
        )
    }
}

// MARK: - Rail and switcher

/// The assistant's app rail (wide layouts, trailing edge): pinned apps to switch between, the open
/// app if it isn't pinned, all apps, and a new one.
struct AppRail: View {
    @Environment(\.modelContext) private var context
    @Query(filter: #Predicate<CanvasApp> { $0.pinned }, sort: \CanvasApp.pinOrder) private var pinnedApps: [CanvasApp]
    let assistant: Assistant
    @Bindable var panel: AppPanelModel

    private var pinned: [CanvasApp] { pinnedApps.filter { $0.ownerID == assistant.id } }

    var body: some View {
        VStack(spacing: 12) {
            ForEach(pinned) { app in icon(app) }
            if let open = panel.openApp, !open.pinned {
                if !pinned.isEmpty { Divider().frame(width: 28) }
                icon(open)
            }
            Divider().frame(width: 28)
            Button("All Apps", systemImage: "square.grid.2x2") { panel.showLibrary = true }
                .help("All of \(assistant.name)'s apps")
            Button("New App", systemImage: "plus") { panel.newApp(owner: assistant, context: context) }
                .help("New app")
            Spacer(minLength: 0)
        }
        .labelStyle(.iconOnly)
        .font(.title3)
        .buttonStyle(.borderless)
        .foregroundStyle(.secondary)
        .padding(.vertical, 14)
        .frame(width: 64)
        .frame(maxHeight: .infinity)
        .background(.bar)
        .overlay(alignment: .leading) { Divider() }
        .animation(.smooth(duration: 0.25), value: pinned.map(\.id))
        .animation(.smooth(duration: 0.25), value: panel.openApp?.id)
    }

    private func icon(_ app: CanvasApp) -> some View {
        let selected = panel.openApp === app
        return Button { panel.toggle(app) } label: {
            CanvasAppIcon(symbol: app.symbol, tint: app.tint.color, size: 42)
                .padding(3)
                .overlay {
                    RoundedRectangle(cornerRadius: 15, style: .continuous)
                        .strokeBorder(selected ? app.tint.color : .clear, lineWidth: 2.5)
                }
                .opacity(selected || app.pinned ? 1 : 0.7)
        }
        .buttonStyle(.plain)
        .help(app.name)
        .accessibilityLabel(app.name)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityHint(selected ? "Closes the app" : "Opens the app")
        .contextMenu {
            Button(selected ? "Close" : "Open", systemImage: selected ? "xmark" : "play.rectangle") { panel.toggle(app) }
            if app.pinned {
                Button("Unpin", systemImage: "pin.slash") {
                    app.pinned = false
                    try? context.save()
                }
                if let index = pinned.firstIndex(where: { $0 === app }) {
                    if index > 0 { Button("Move Up", systemImage: "arrow.up") { swap(index, index - 1) } }
                    if index < pinned.count - 1 { Button("Move Down", systemImage: "arrow.down") { swap(index, index + 1) } }
                }
            }
        }
    }

    private func swap(_ a: Int, _ b: Int) {
        var ordered = pinned
        ordered.swapAt(a, b)
        for (i, app) in ordered.enumerated() { app.pinOrder = i }
        try? context.save()
    }
}

/// Compact layouts: the pinned apps (and the open one) in a row, for one-tap switching.
struct AppSwitcherStrip: View {
    @Query(filter: #Predicate<CanvasApp> { $0.pinned }, sort: \CanvasApp.pinOrder) private var pinnedApps: [CanvasApp]
    let owner: UUID?
    @Bindable var panel: AppPanelModel
    var iconSize: CGFloat

    var body: some View {
        let pinned = pinnedApps.filter { $0.ownerID == owner }
        let apps = pinned + (panel.openApp.map { $0.pinned ? [] : [$0] } ?? [])
        HStack(spacing: 6) {
            ForEach(apps) { app in
                let selected = panel.openApp === app
                Button { panel.open(app) } label: {
                    CanvasAppIcon(symbol: app.symbol, tint: app.tint.color, size: iconSize)
                        .padding(2)
                        .overlay {
                            RoundedRectangle(cornerRadius: iconSize * 0.3, style: .continuous)
                                .strokeBorder(selected ? app.tint.color : .clear, lineWidth: 2)
                        }
                        .opacity(selected ? 1 : 0.75)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(app.name)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
            Button("All Apps", systemImage: "square.grid.2x2") { panel.showLibrary = true }
                .labelStyle(.iconOnly)
                .foregroundStyle(.secondary)
                .frame(width: iconSize + 4, height: iconSize + 4)
        }
    }
}

// MARK: - Pin limit

struct PinConflict: Identifiable {
    let app: CanvasApp
    let pinned: [CanvasApp]
    var id: UUID { app.id }
}

extension View {
    /// "The rail is full": pick a pinned app to replace.
    func pinConflictDialog(_ conflict: Binding<PinConflict?>) -> some View {
        modifier(PinConflictDialog(conflict: conflict))
    }
}

private struct PinConflictDialog: ViewModifier {
    @Environment(\.modelContext) private var context
    @Binding var conflict: PinConflict?

    func body(content: Content) -> some View {
        content.confirmationDialog("Replace a pinned app?", isPresented: Binding(get: { conflict != nil }, set: { if !$0 { conflict = nil } }),
                                   titleVisibility: .visible, presenting: conflict) { conflict in
            ForEach(conflict.pinned) { old in
                Button("Replace \(old.name)") {
                    conflict.app.pin(in: context, replacing: old)
                    try? context.save()
                }
            }
        } message: { _ in
            Text("Up to \(CanvasApp.maxPinned) apps fit on the rail.")
        }
    }
}

// MARK: - Export

/// The app as a standalone `.html` file for the share sheet.
struct CanvasExport: Transferable {
    let name: String
    let html: String

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .html) { export in
            let safe = export.name.components(separatedBy: CharacterSet(charactersIn: "/\\:?%*|\"<>")).joined(separator: "-")
            let url = FileManager.default.temporaryDirectory.appending(path: "\(safe.isEmpty ? "App" : safe).html")
            try Data(export.html.utf8).write(to: url, options: .atomic)
            return SentTransferredFile(url)
        }
    }
}

// MARK: - Ask bar

/// When the app fills the screen (compact or expanded), this stands in for the composer: talk or type
/// to the assistant about the app, in the same conversation.
struct AppAskBar: View {
    @Environment(AppModel.self) private var appModel
    @Bindable var controller: ConversationController
    let app: CanvasApp
    var onShowBackgroundTasks: () -> Void = {}
    @State private var text = ""
    @State private var showReply = false
    @FocusState private var focused: Bool

    var body: some View {
        let bgTasks = controller.barBackgroundTasks
        VStack(spacing: 8) {
            if !bgTasks.isEmpty {
                BackgroundTasksBar(
                    tasks: bgTasks,
                    tint: app.tint.color,
                    onInspect: onShowBackgroundTasks,
                    onOpenApp: { appModel.openAppRequest = $0 },
                    onCancel: { appModel.tasks.cancel($0.id) },
                    onDismiss: { appModel.tasks.dismissFromBar($0.id) }
                )
            }
            if showReply || controller.phase != .idle {
                AskBarReplyLine(controller: controller, showReply: $showReply)
            }
            HStack(spacing: 8) {
                MicrophoneMuteButton(controller: controller)
                    .accessibilityIdentifier("canvas.mute")
                TextField("Ask \(controller.assistant.name) to change this…", text: $text, axis: .vertical)
                    .lineLimit(1...4)
                    .focused($focused)
                    .submitLabel(.send)
                    .onSubmit(send)
                if !text.isEmpty {
                    Button("Send", systemImage: "arrow.up", action: send)
                        .labelStyle(.iconOnly)
                        .buttonStyle(.glassProminent)
                        .buttonBorderShape(.circle)
                        .tint(app.tint.color)
                } else {
                    Button {
                        showReply = true
                        controller.primaryAction()
                    } label: {
                        Image(systemName: controller.phase == .listening ? "waveform" : controller.phase == .idle ? "mic.fill" : "stop.fill")
                            .contentTransition(.symbolEffect(.replace))
                            .frame(width: 22, height: 22)
                    }
                    .buttonStyle(.glass)
                    .buttonBorderShape(.circle)
                    .accessibilityLabel(controller.phase == .idle ? "Talk" : "Stop")
                }
            }
            .padding(6)
            .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 24, style: .continuous))
        }
        .animation(.smooth(duration: 0.25), value: controller.phase)
    }

    private func send() {
        let request = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !request.isEmpty else { return }
        text = ""
        focused = false
        showReply = true
        if controller.phase != .idle { controller.interrupt() }
        controller.send(request)
    }

    /// What the assistant is told with each request while an app is open (including live user activity and JS errors).
    @MainActor
    static func requestContext(_ document: CanvasDocument) -> ConversationController.RequestContext {
        var result = requestContext(document.app)
        if let activityNote = document.liveActivityContextNote() {
            result.note += "\n" + activityNote
        }
        return result
    }

    /// What the assistant is told with each request while an app is open (including JavaScript errors).
    @MainActor
    static func requestContext(_ app: CanvasApp) -> ConversationController.RequestContext {
        var note = "[The user has their app \"\(app.name)\" open (id \(app.shortID), version \(app.version)). "
            + "To use this app or inspect its live state, discover its actions with list_app_tools and invoke call_app_tool for this id. "
            + "For changes to how the app is built, use read_app and update_app.]"
        let errors = CanvasErrorLog.shared.errors(for: app.shortID)
        if !errors.isEmpty { note += "\n[JavaScript errors in the app: " + errors.joined(separator: " | ") + "]" }
        return .init(note: note, label: app.name)
    }
}

/// The reply strip above the ask field. It reads the live reply text itself, so streaming tokens
/// re-evaluate this strip rather than the whole ask bar.
private struct AskBarReplyLine: View {
    let controller: ConversationController
    @Binding var showReply: Bool
    @Query private var latest: [ChatMessage]

    init(controller: ConversationController, showReply: Binding<Bool>) {
        self.controller = controller
        _showReply = showReply
        _latest = Query(ChatMessage.latest(in: controller.conversation.id))
    }

    private var text: String {
        if let error = controller.errorMessage { return error }
        if controller.hasLiveReply { return controller.liveReplyText }
        if controller.phase == .idle, let last = latest.first, !last.isUser { return last.text }
        return controller.statusText
    }

    var body: some View {
        HStack(spacing: 6) {
            LiveReplyLine(text: text)
                .font(.subheadline)
                .foregroundStyle(controller.errorMessage == nil ? Color.primary : Color.red)
            if controller.canMoveToBackground {
                Button {
                    controller.moveCurrentTurnToBackground()
                    showReply = false
                } label: {
                    Image(systemName: "pip.enter")
                        .font(.caption)
                        .padding(6)
                }
                .accessibilityLabel("Continue in background")
            }
            Button {
                if controller.phase != .idle { controller.stopEverything() }
                showReply = false
            } label: {
                Image(systemName: controller.phase == .idle ? "xmark" : "stop.fill")
                    .font(.caption)
                    .padding(6)
            }
            .accessibilityLabel(controller.phase == .idle ? "Dismiss reply" : "Stop reply")
        }
        .padding(.leading, 12)
        .padding(.trailing, 4)
        .padding(.vertical, 2)
        .glassEffect(.regular, in: .capsule)
    }
}

/// Latest JavaScript errors per app, so a request like "fix it" includes them.
@MainActor
final class CanvasErrorLog {
    static let shared = CanvasErrorLog()
    private var log: [String: [String]] = [:]
    func errors(for id: String) -> [String] { log[id] ?? [] }
    func set(_ errors: [String], for id: String) { log[id] = errors }
}
