import Foundation
import Observation
import ReverbKit
import SwiftData

/// Drives one assistant's voice loop: listen → Whisper → Pi agent → Reverb speech → listen.
@MainActor
@Observable
final class ConversationController {
    enum Phase: Equatable {
        case idle, listening, transcribing, thinking, responding, speaking

        var label: String {
            switch self {
            case .idle: "Tap to talk"
            case .listening: "Listening…"
            case .transcribing: "Transcribing…"
            case .thinking: "Thinking…"
            case .responding: "Responding…"
            case .speaking: "Speaking…"
            }
        }
    }

    struct ToolActivity: Identifiable, Equatable {
        let id: String
        let name: String
        var isRunning: Bool
        var isError: Bool

        var displayName: String {
            let base = name.hasPrefix("mcp__") ? (name.split(separator: "__").last.map(String.init) ?? name) : name
            return base.replacingOccurrences(of: "_", with: " ").capitalized
        }

        var symbol: String {
            if ["remember", "recall", "update_memory", "forget"].contains(name) { return "brain" }
            if name.contains("skill") { return "wand.and.stars" }
            if name.contains("search") { return "magnifyingglass" }
            if name.contains("fetch") || name.contains("web") { return "globe" }
            if name.contains("date") || name.contains("time") { return "clock" }
            if name.hasPrefix("mcp__") { return "puzzlepiece.extension" }
            return "wrench.and.screwdriver"
        }
    }

    private(set) var phase: Phase = .idle
    private(set) var streamingText = ""
    private(set) var tools: [ToolActivity] = []
    private(set) var lastUserText: String?
    var draft = ""
    var errorMessage: String?
    /// Hold-to-talk (no auto end-of-speech) is active.
    private(set) var isPushToTalk = false

    let assistant: Assistant
    private(set) var conversation: Conversation

    @ObservationIgnored private let app: AppModel
    @ObservationIgnored private let context: ModelContext
    @ObservationIgnored private var session: PiSession?
    @ObservationIgnored private var sessionSignature = ""
    @ObservationIgnored private var runTask: Task<Void, Never>?
    @ObservationIgnored private var pipeline: SpeechPipeline?
    @ObservationIgnored private var loopEnabled = false

    init(assistant: Assistant, app: AppModel, context: ModelContext) {
        self.assistant = assistant
        self.app = app
        self.context = context
        if let latest = assistant.latestConversation {
            conversation = latest
        } else {
            let fresh = Conversation(assistant: assistant)
            context.insert(fresh)
            conversation = fresh
        }
    }

    var messages: [ChatMessage] { conversation.orderedMessages }
    var isBusy: Bool { phase != .idle }

    // MARK: Lifecycle

    func activate() {
        app.audio.onCaptureEvent = { [weak self] event in self?.handleCapture(event) }
    }

    func deactivate() {
        stopEverything()
        session?.close()
        session = nil
    }

    func newConversation() {
        stopEverything()
        session?.close()
        session = nil
        if conversation.messages.isEmpty { return }
        let fresh = Conversation(assistant: assistant)
        context.insert(fresh)
        conversation = fresh
        try? context.save()
    }

    func open(_ conversation: Conversation) {
        stopEverything()
        session?.close()
        session = nil
        self.conversation = conversation
    }

    // MARK: Voice input

    /// Main orb action: start listening, stop & send, or interrupt the assistant.
    func primaryAction() {
        switch phase {
        case .idle: startListening(handsFreeLoop: app.handsFree)
        case .listening: finishListening()
        case .transcribing: break
        case .thinking, .responding, .speaking:
            interrupt()
            startListening(handsFreeLoop: app.handsFree)
        }
    }

    func startListening(handsFreeLoop: Bool, pushToTalk: Bool = false) {
        errorMessage = nil
        loopEnabled = handsFreeLoop
        isPushToTalk = pushToTalk
        guard app.speech.isReady || app.speech.isInstalled(app.speech.selectedVariant) else {
            errorMessage = "Download a speech recognition model in Settings → On-device models to talk. You can still type below."
            return
        }
        Task {
            guard await Self.requestMicrophone() else {
                errorMessage = SpeechError.microphoneDenied.localizedDescription
                return
            }
            if !app.speech.isReady { await app.speech.prepare() }
            do {
                pipeline?.cancel()
                app.audio.stopPlayback()
                app.audio.setBargeInMonitoring(false)
                try app.audio.beginCapture(silenceTimeout: pushToTalk ? nil : app.silenceTimeout)
                phase = .listening
            } catch {
                errorMessage = "Couldn't start the microphone: \(error.localizedDescription)"
                phase = .idle
            }
        }
    }

    func finishListening() {
        guard phase == .listening else { return }
        isPushToTalk = false
        let samples = app.audio.endCapture()
        phase = .transcribing
        Task {
            do {
                let text = try await app.speech.transcribe(samples)
                if text.isEmpty {
                    if loopEnabled && samples.count > 16_000 { startListening(handsFreeLoop: true) } else { phase = .idle }
                    return
                }
                send(text)
            } catch {
                errorMessage = error.localizedDescription
                phase = .idle
            }
        }
    }

    func cancelListening() {
        app.audio.cancelCapture()
        isPushToTalk = false
        loopEnabled = false
        phase = .idle
    }

    private func handleCapture(_ event: CaptureProcessor.Event) {
        switch event {
        case .endOfSpeech, .maxDurationReached:
            if phase == .listening, !isPushToTalk { finishListening() }
        case .bargeIn:
            if phase == .speaking || phase == .responding {
                interrupt()
                startListening(handsFreeLoop: true)
            }
        case .speechStarted:
            break
        }
    }

    // MARK: Sending

    func sendDraft() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        draft = ""
        loopEnabled = false
        if phase != .idle { interrupt() }
        send(text)
    }

    func send(_ text: String) {
        runTask?.cancel()
        errorMessage = nil
        lastUserText = text
        let userMessage = ChatMessage(role: "user", text: text)
        userMessage.conversation = conversation
        context.insert(userMessage)
        if conversation.messages.count <= 1 { conversation.title = Self.title(from: text) }
        conversation.updatedAt = Date()
        try? context.save()

        phase = .thinking
        streamingText = ""
        tools = []
        let speak = app.speakResponses
        let voiceProfile = currentVoice()
        let language = voiceProfile?.language ?? "en"
        let pipeline = speak ? SpeechPipeline(voiceService: app.voices, voice: voiceProfile?.reverbVoice, language: language) : nil
        self.pipeline = pipeline

        runTask = Task {
            var fullText = ""
            var usedTools: [String] = []
            var failure: String?
            do {
                let session = try await ensureSession()
                for try await event in session.send(text) {
                    if Task.isCancelled { break }
                    switch event {
                    case .textDelta(let delta):
                        if phase == .thinking { phase = .responding; enableBargeIn() }
                        streamingText += delta
                        fullText += delta
                        pipeline?.feed(delta)
                    case .thinkingDelta:
                        break
                    case .toolStarted(let id, let name, _):
                        tools.append(ToolActivity(id: id, name: name, isRunning: true, isError: false))
                        if !usedTools.contains(name) { usedTools.append(name) }
                        if !fullText.isEmpty && !fullText.hasSuffix("\n") { fullText += "\n\n"; streamingText += "\n\n"; pipeline?.feed("\n") }
                    case .toolFinished(let id, _, _, let isError):
                        if let i = tools.firstIndex(where: { $0.id == id }) {
                            tools[i].isRunning = false
                            tools[i].isError = isError
                        }
                    case .messageCompleted:
                        break
                    case .agentEnd:
                        break
                    case .error(let message):
                        failure = message
                    }
                }
            } catch is CancellationError {
            } catch {
                failure = error.localizedDescription
            }

            let cancelled = Task.isCancelled || pipeline?.isCancelled == true
            let trimmed = fullText.trimmingCharacters(in: .whitespacesAndNewlines)
            // On interrupt, `interrupt()` already persisted the partial reply.
            if !trimmed.isEmpty && !cancelled {
                let reply = ChatMessage(role: "assistant", text: trimmed, toolCalls: usedTools)
                reply.conversation = conversation
                context.insert(reply)
                conversation.updatedAt = Date()
                try? context.save()
            }
            streamingText = ""
            if let failure, !cancelled {
                errorMessage = Self.friendly(failure)
                pipeline?.cancel()
                phase = .idle
                return
            }
            guard !cancelled else { return }
            if let pipeline {
                pipeline.finish()
                phase = .speaking
                enableBargeIn()
                await pipeline.waitUntilDone()
                app.audio.setBargeInMonitoring(false)
                guard !pipeline.isCancelled, !Task.isCancelled else { return }
            }
            phase = .idle
            if loopEnabled { startListening(handsFreeLoop: true) }
        }
    }

    private func enableBargeIn() {
        #if targetEnvironment(simulator)
        app.audio.setBargeInMonitoring(false)
        #else
        app.audio.setBargeInMonitoring(app.bargeIn && app.speakResponses)
        #endif
    }

    /// Stops the current reply (text + audio) but keeps the conversation.
    func interrupt() {
        runTask?.cancel()
        runTask = nil
        session?.abort()
        pipeline?.cancel()
        pipeline = nil
        app.audio.setBargeInMonitoring(false)
        if !streamingText.isEmpty {
            let partial = ChatMessage(role: "assistant", text: streamingText.trimmingCharacters(in: .whitespacesAndNewlines) + " …")
            partial.conversation = conversation
            context.insert(partial)
            try? context.save()
        }
        streamingText = ""
        tools = tools.map { var t = $0; t.isRunning = false; return t }
        phase = .idle
    }

    func stopEverything() {
        loopEnabled = false
        if phase == .listening { app.audio.cancelCapture() }
        interrupt()
    }

    // MARK: Session

    private func ensureSession() async throws -> PiSession {
        guard app.auth.isSignedIn else { throw AuthError.notSignedIn }
        try await app.ensurePi()
        let modelId = await app.resolvedModelId(for: assistant)
        // Fresh credentials every turn: refreshed OAuth tokens or edited headers start a new session.
        let servers = await app.mcp.resolvedConfigs(for: enabledServers())
        let serverSignature = servers.map { "\($0.id)=\($0.url)#\($0.headers.sorted { $0.key < $1.key }.map { "\($0.key):\($0.value)" }.joined(separator: ";").hashValue)" }
        // Memory + skills: changes (from the editor or the agent's own tools) refresh the session.
        let toolbox = AssistantToolbox(assistant: assistant, context: context)
        let signature = [assistant.systemPrompt, modelId, assistant.reasoningEffort, assistant.name,
                         serverSignature.joined(separator: ","), String(assistant.nativeToolsEnabled),
                         currentVoice()?.language ?? "", toolbox.fingerprint].joined(separator: "|")
        if let session, signature == sessionSignature { return session }
        session?.close()
        // History excludes the message we're about to send (it's the last user message).
        var history = conversation.orderedMessages.filter { !$0.isError }
        if let last = history.last, last.isUser { history.removeLast() }
        let config = PiSessionConfig(
            id: conversation.id.uuidString + "-" + UUID().uuidString.prefix(8),
            systemPrompt: systemPrompt() + toolbox.promptSections,
            modelId: modelId,
            reasoning: assistant.reasoningEffort == "off" ? nil : assistant.reasoningEffort,
            history: history.suffix(40).map { PiChatMessage(role: $0.isUser ? .user : .assistant, text: $0.text) },
            mcpServers: servers,
            nativeTools: app.nativeTools(for: assistant) + toolbox.tools()
        )
        let newSession = try await app.pi.makeSession(config)
        if !newSession.warnings.isEmpty {
            errorMessage = newSession.warnings.joined(separator: "\n")
        }
        session = newSession
        sessionSignature = signature
        return newSession
    }

    private func enabledServers() -> [MCPServer] {
        let ids = Set(assistant.mcpServerIDs)
        guard !ids.isEmpty else { return [] }
        let all = (try? context.fetch(FetchDescriptor<MCPServer>())) ?? []
        return all.filter { ids.contains($0.id) && $0.enabled }
    }

    private func currentVoice() -> VoiceProfile? {
        guard let id = assistant.voiceID else { return nil }
        return try? context.fetch(FetchDescriptor<VoiceProfile>(predicate: #Predicate { $0.id == id })).first
    }

    private func systemPrompt() -> String {
        let now = Date.now.formatted(date: .complete, time: .shortened)
        let language = currentVoice()?.languageDisplayName ?? "English"
        return """
        \(assistant.systemPrompt)

        # How this conversation works
        Your name is \(assistant.name). You are talking with the user through a voice app on their iPhone. \
        Their words are transcribed on-device by Whisper, so expect occasional transcription mistakes and \
        infer what they meant. Your reply is read aloud by a text-to-speech voice that speaks \(language).
        - Reply conversationally and concisely — usually one to four sentences — unless the user asks for depth.
        - Do not use markdown, bullet lists, tables, code blocks, emoji or raw URLs unless the user explicitly \
        asks; write numbers, units and abbreviations the way they should be spoken.
        - When you look something up, summarize what you found in plain speech and name the source.
        - If you need a detail from the user, ask one short question.

        Current date and time: \(now) (\(TimeZone.current.identifier)). User locale: \(Locale.current.identifier).
        """
    }

    // MARK: Helpers

    static func requestMicrophone() async -> Bool {
        await withCheckedContinuation { cont in
            AVAudioApplicationBridge.requestRecordPermission { cont.resume(returning: $0) }
        }
    }

    private static func title(from text: String) -> String {
        let words = text.split(separator: " ").prefix(7).joined(separator: " ")
        return words.count < text.count ? words + "…" : words
    }

    private static func friendly(_ message: String) -> String {
        if message.contains("401") || message.localizedCaseInsensitiveContains("unauthorized") {
            return "ChatGPT rejected the request. Try signing out and back in from Settings."
        }
        if message.contains("429") || message.localizedCaseInsensitiveContains("usage limit") {
            return "You've hit your ChatGPT plan's usage limit. Try again later or pick a smaller model."
        }
        return message
    }
}
