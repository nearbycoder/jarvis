import Foundation
import Observation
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

    private(set) var availableModels: [PiModelInfo] = []
    private(set) var piStatus: PiStatus = .stopped
    private(set) var didBootstrap = false

    enum PiStatus: Equatable { case stopped, starting, running, failed(String) }

    // Preferences
    var defaultModelId: String { didSet { defaults.set(defaultModelId, forKey: Keys.defaultModel) } }
    var handsFree: Bool { didSet { defaults.set(handsFree, forKey: Keys.handsFree) } }
    var bargeIn: Bool { didSet { defaults.set(bargeIn, forKey: Keys.bargeIn) } }
    var speakResponses: Bool { didSet { defaults.set(speakResponses, forKey: Keys.speak) } }
    var silenceTimeout: Double { didSet { defaults.set(silenceTimeout, forKey: Keys.silence) } }

    @ObservationIgnored private let defaults = UserDefaults.standard
    private enum Keys {
        static let defaultModel = "defaultModelId"
        static let handsFree = "handsFree"
        static let bargeIn = "bargeIn"
        static let speak = "speakResponses"
        static let silence = "silenceTimeout"
    }

    init() {
        let auth = ChatGPTAuthService()
        self.auth = auth
        speech = SpeechRecognitionService()
        voices = VoiceService()
        let pi = PiRuntime(credentials: { try await auth.accessToken() })
        self.pi = pi
        mcp = MCPService(pi: pi)
        defaults.register(defaults: [Keys.handsFree: true, Keys.bargeIn: true, Keys.speak: true, Keys.silence: 1.2])
        defaultModelId = defaults.string(forKey: Keys.defaultModel) ?? ""
        handsFree = defaults.bool(forKey: Keys.handsFree)
        bargeIn = defaults.bool(forKey: Keys.bargeIn)
        speakResponses = defaults.bool(forKey: Keys.speak)
        silenceTimeout = defaults.double(forKey: Keys.silence)
    }

    func bootstrap(context: ModelContext) async {
        guard !didBootstrap else { return }
        didBootstrap = true
        await DataSeeder.seedIfNeeded(context: context, voices: voices)
        await voices.refreshState()
        await speech.loadIfInstalled()
        Task { try? await ensurePi() }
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
