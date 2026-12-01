import Foundation
import Observation
import ReverbKit
import SwiftData
import SwiftUI

/// Composition root: owns the long-lived services shared by every scene.
@MainActor
@Observable
final class AppModel {
    let auth: ChatGPTAuthService
    let speech: SpeechRecognitionService
    let voices: VoiceService
    let audio = AudioEngineHub.shared
    @ObservationIgnored let pi: PiRuntime
    let mcp: MCPService
    let tasks = BackgroundTaskManager()
    let schedules = ScheduleManager.shared

    private(set) var availableModels: [PiModelInfo] = []
    private(set) var piStatus: PiStatus = .stopped
    private(set) var didBootstrap = false

    enum PiStatus: Equatable { case stopped, starting, running, failed(String) }

    /// All windows share one microphone, playback engine and active assistant.
    private(set) var activeConversation: ConversationController?

    @discardableResult
    func selectAssistant(_ assistant: Assistant, context: ModelContext) -> ConversationController {
        if let current = activeConversation, current.assistant.id == assistant.id { return current }
        endConversation()
        let controller = ConversationController(assistant: assistant, app: self, context: context)
        activeConversation = controller
        controller.activate()
        return controller
    }

    func endConversation() {
        activeConversation?.deactivate()
        activeConversation = nil
    }

    /// An explicit voice preview takes the audio route from the current conversation.
    func previewVoice(_ text: String, voice: ReverbVoice?, language: String, preferReference: Bool = false) async {
        activeConversation?.stopEverything()
        await voices.preview(text, voice: voice, language: language, preferReference: preferReference)
    }

    // Preferences
    var defaultModelId: String { didSet { defaults.set(defaultModelId, forKey: Keys.defaultModel) } }
    /// How the mic opens: tap the orb, keep listening (hands-free), or hold the orb (push to talk).
    var talkMode: TalkMode {
        didSet {
            defaults.set(talkMode.rawValue, forKey: Keys.talkMode)
            defaults.set(talkMode == .handsFree, forKey: Keys.handsFree)
        }
    }
    /// Hands-free conversation (a talk mode).
    var handsFree: Bool {
        get { talkMode == .handsFree }
        set { talkMode = newValue ? .handsFree : (talkMode == .handsFree ? .tap : talkMode) }
    }
    /// The mic never opens on its own (no barge-in, follow-ups or hands-free listening); replies keep
    /// playing. Tapping or holding the orb unmutes. Not persisted: every launch starts unmuted.
    var micMuted = false

    /// A canvas app to open (by short id), e.g. from a card in a conversation. `RootView` switches to the
    /// assistant that owns it; that assistant's conversation opens it in its app panel.
    var openAppRequest: String?

    /// Jumps to a specific assistant + conversation (and optional created app), e.g. when tapping a
    /// completed background task notification or scheduled update deep link.
    struct OpenConversationRequest: Equatable {
        let id = UUID()
        var assistantID: UUID
        var conversationID: UUID
        var appShortID: String?
        /// Specific assistant message to read aloud on open (nil falls back to the latest reply when `speakResponse` is true).
        var speakMessageID: UUID? = nil
        var speakResponse: Bool = false
    }
    var openConversationRequest: OpenConversationRequest?

    /// Articles from the share sheet waiting to be sent (oldest first); `RootView` routes them.
    private(set) var pendingShares: [SharedArticle] = []

    /// Picks up anything the share extension queued.
    func checkShareInbox() {
        let incoming = ShareInbox.takeAll()
        if !incoming.isEmpty { pendingShares.append(contentsOf: incoming) }
    }

    func takeShare(_ id: SharedArticle.ID) -> SharedArticle? {
        guard let index = pendingShares.firstIndex(where: { $0.id == id }) else { return nil }
        return pendingShares.remove(at: index)
    }

    /// Points a share at a concrete assistant (falls back to the first if it was deleted).
    func routeShare(_ id: SharedArticle.ID, to assistantID: UUID) {
        guard let index = pendingShares.firstIndex(where: { $0.id == id }) else { return }
        pendingShares[index].assistantID = assistantID
    }
    var bargeIn: Bool { didSet { defaults.set(bargeIn, forKey: Keys.bargeIn) } }
    var speakResponses: Bool { didSet { defaults.set(speakResponses, forKey: Keys.speak) } }
    var silenceTimeout: Double { didSet { defaults.set(silenceTimeout, forKey: Keys.silence) } }
    /// Keep listening briefly after a spoken reply so follow-ups don't need a tap.
    var followUpWindow: Bool { didSet { defaults.set(followUpWindow, forKey: Keys.followUp) } }
    /// Talking (or typing) over a reply queues the request instead of cutting the reply off.
    var queueTalkOver: Bool { didSet { defaults.set(queueTalkOver, forKey: Keys.queueTalkOver) } }
    /// Offload heavy tasks (building apps, HTML documents, deep research) to concurrent background workers.
    var backgroundProcessing: Bool { didSet { defaults.set(backgroundProcessing, forKey: Keys.backgroundProcessing) } }
    /// Show how long each stage of the last turn took, under the orb.
    var showTiming: Bool { didSet { defaults.set(showTiming, forKey: Keys.showTiming) } }

    @ObservationIgnored private let defaults = UserDefaults.standard
    private enum Keys {
        static let defaultModel = "defaultModelId"
        static let handsFree = "handsFree"
        static let talkMode = "talkMode"
        static let bargeIn = "bargeIn"
        static let speak = "speakResponses"
        static let silence = "silenceTimeout"
        static let followUp = "followUpWindow"
        static let queueTalkOver = "queueTalkOver"
        static let backgroundProcessing = "backgroundProcessing"
        static let showTiming = "showResponseTiming"
    }

    init() {
        let auth = ChatGPTAuthService()
        self.auth = auth
        speech = SpeechRecognitionService()
        voices = VoiceService()
        let pi = PiRuntime(credentials: { try await auth.accessToken() })
        self.pi = pi
        mcp = MCPService(pi: pi)
        defaults.register(defaults: [Keys.handsFree: true, Keys.bargeIn: true, Keys.speak: true, Keys.silence: 1.0, Keys.followUp: true,
                                       Keys.queueTalkOver: true, Keys.backgroundProcessing: true, Keys.showTiming: false])
        defaultModelId = defaults.string(forKey: Keys.defaultModel) ?? ""
        talkMode = defaults.string(forKey: Keys.talkMode).flatMap(TalkMode.init(rawValue:))
            ?? (defaults.bool(forKey: Keys.handsFree) ? .handsFree : .tap)
        bargeIn = defaults.bool(forKey: Keys.bargeIn)
        speakResponses = defaults.bool(forKey: Keys.speak)
        silenceTimeout = defaults.double(forKey: Keys.silence)
        followUpWindow = defaults.bool(forKey: Keys.followUp)
        queueTalkOver = defaults.bool(forKey: Keys.queueTalkOver)
        backgroundProcessing = defaults.bool(forKey: Keys.backgroundProcessing)
        showTiming = defaults.bool(forKey: Keys.showTiming)
    }

    func bootstrap(context: ModelContext) async {
        guard !didBootstrap else { return }
        didBootstrap = true
        await DataSeeder.seedIfNeeded(context: context, voices: voices)
        CanvasApp.normalizeOwnership(in: context)
        // Boot Pi, load Reverb, and load Whisper concurrently instead of waiting on each in turn.
        Task { try? await ensurePi() }
        async let voiceReady: Void = voices.refreshState()
        async let speechReady: Void = speech.loadIfInstalled()
        _ = await (voiceReady, speechReady)
    }

    // MARK: Pi harness

    func ensurePi() async throws {
        switch piStatus {
        case .running: return
        default: break
        }
        piStatus = .starting
        do {
            pi.reattachIfNeeded()
            try await pi.start()
            piStatus = .running
            if auth.isSignedIn { await refreshModels() }
        } catch {
            piStatus = .failed(error.localizedDescription)
            throw error
        }
    }

    func refreshModels() async {
        do {
            try await ensurePi()
            let models = try await pi.availableModels()
            if !models.isEmpty { availableModels = models }
        } catch {
            // Model list is cosmetic; sessions still work with the stored id.
        }
    }

    /// The model to use for an assistant: its own choice, else the app default, else Pi's first.
    func resolvedModelId(for assistant: Assistant) async -> String {
        if availableModels.isEmpty { await refreshModels() }
        let ids = Set(availableModels.map(\.id))
        for candidate in [assistant.modelId, defaultModelId] where !candidate.isEmpty {
            if ids.isEmpty || ids.contains(candidate) { return candidate }
        }
        return availableModels.first?.id ?? "gpt-6.2-sol"
    }

    func modelName(for id: String) -> String {
        if id.isEmpty { return "Default" }
        return availableModels.first { $0.id == id }?.name ?? id
    }

    /// Native Swift tools offered to the agent (web search/fetch, date/time).
    func nativeTools(for assistant: Assistant) -> [PiNativeTool] {
        assistant.nativeToolsEnabled ? NativeTools.builtIn() : []
    }
}

enum TalkMode: String, CaseIterable, Identifiable, Sendable {
    /// Tap the orb to talk; end of speech is detected automatically.
    case tap
    /// Keeps listening after every reply until you stop it.
    case handsFree
    /// Hold the orb (or the space bar) while talking; release to send. The mic is closed otherwise.
    case pushToTalk

    var id: String { rawValue }

    var title: String {
        switch self {
        case .tap: "Tap to talk"
        case .handsFree: "Hands-free"
        case .pushToTalk: "Push to talk"
        }
    }

    var symbol: String {
        switch self {
        case .tap: "hand.tap"
        case .handsFree: "infinity"
        case .pushToTalk: "button.horizontal.top.press"
        }
    }
}
