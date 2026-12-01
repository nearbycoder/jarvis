import Foundation
import Observation
import OSLog
import ReverbKit
import SwiftData
import UIKit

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
            if name.contains("background_task") { return "cpu" }
            if name.contains("scheduled_task") { return "calendar.badge.clock" }
            if name.contains("voice") { return "person.wave.2" }
            if name.contains("skill") { return "wand.and.stars" }
            if name == "image_search" { return "photo.on.rectangle" }
            if name.contains("file") { return "doc.richtext" }
            if name.contains("app_tool") { return "hand.tap" }
            if name.hasSuffix("_app") || name.hasSuffix("_apps") { return "app.badge" }
            if name.contains("search") { return "magnifyingglass" }
            if name.contains("fetch") || name.contains("web") { return "globe" }
            if name.contains("date") || name.contains("time") { return "clock" }
            if name.hasPrefix("mcp__") { return "puzzlepiece.extension" }
            return "wrench.and.screwdriver"
        }
    }

    private(set) var phase: Phase = .idle { didSet { refreshLiveReplyFlags() } }
    private var preparingMicrophone = false
    private(set) var streamingText = "" { didSet { refreshLiveReplyFlags() } }
    /// Whether reply text is streaming in. Flips only when streaming starts or stops, so views that
    /// need the fact (not the text) aren't re-evaluated for every token.
    private(set) var isStreamingReply = false
    /// Whether `liveReplyText` has anything to show. Flips only on transitions, like `isStreamingReply`.
    private(set) var hasLiveReply = false
    /// The finished reply being read aloud.
    private var speakingText = "" { didSet { refreshLiveReplyFlags() } }
    private(set) var tools: [ToolActivity] = []
    /// Documents the agent made during the reply in progress.
    private(set) var streamingFileIDs: [String] = []
    /// Apps the agent created or changed during the reply in progress.
    private(set) var streamingAppIDs: [String] = []
    private(set) var lastUserText: String?
    var draft = ""
    var errorMessage: String?
    /// Hold-to-talk (no auto end-of-speech) is active.
    private(set) var isPushToTalk = false
    /// Why the mic is open: a normal turn, the short window after a reply, or checking a barge-in.
    private(set) var listeningMode: ListeningMode = .normal
    /// Transient, non-error feedback ("Didn't catch that").
    private(set) var hint: String?

    enum ListeningMode: Equatable { case normal, followUp, bargeIn }

    /// A request made while a reply was still going; sent when that reply finishes.
    struct QueuedTurn: Identifiable, Equatable {
        let id = UUID()
        let text: String
        let byVoice: Bool
    }

    /// Requests waiting for the current reply to finish (queue mode).
    private(set) var queue: [QueuedTurn] = []

    /// How long each stage of a turn took. Filled in live while the turn runs.
    struct TurnTiming: Equatable {
        /// End of speech → transcript (nil for typed turns).
        var transcribe: Duration?
        /// Send → agent session ready.
        var prepare: Duration?
        /// Send → first word from the model.
        var firstText: Duration?
        /// Send → first audio playing.
        var firstAudio: Duration?

        var summary: String {
            func f(_ d: Duration) -> String {
                let s = Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18
                return s.formatted(.number.precision(.fractionLength(1))) + "s"
            }
            var parts: [String] = []
            if let transcribe { parts.append("Heard \(f(transcribe))") }
            if let prepare { parts.append("Ready \(f(prepare))") }
            if let firstText { parts.append("First word \(f(firstText))") }
            if let firstAudio { parts.append("Voice \(f(firstAudio))") }
            return parts.joined(separator: " · ")
        }
    }

    /// Timing of the latest turn (shown under the orb when enabled in Settings).
    private(set) var lastTiming: TurnTiming?

    /// Specific assistant message currently being read aloud (e.g. from a notification deep link).
    private(set) var speakingMessageID: UUID?

    /// Live text while generating, then the saved text while the voice finishes playing.
    var liveReplyText: String {
        if !streamingText.isEmpty { return streamingText }
        return phase == .speaking ? speakingText : ""
    }

    private func refreshLiveReplyFlags() {
        let streaming = !streamingText.isEmpty
        if streaming != isStreamingReply { isStreamingReply = streaming }
        let live = streaming || (phase == .speaking && !speakingText.isEmpty)
        if live != hasLiveReply { hasLiveReply = live }
    }

    /// One-shot signal telling `ConversationView` to open an app created or updated by a completed background task.
    struct DeliveredAppEvent: Equatable {
        let id = UUID()
        let shortID: String
    }
    private(set) var deliveredAppEvent: DeliveredAppEvent?

    /// Optional Pi runtime override used by automated self-tests against the mock backend.
    @ObservationIgnored var runtimeOverride: PiRuntime?

    /// Status line under the orb.
    var statusText: String {
        if preparingMicrophone { return "Starting microphone…" }
        if isPushToTalk { return listeningMode == .bargeIn ? "Release to send · reply paused" : "Release to send" }
        if phase == .listening {
            switch listeningMode {
            case .followUp: return "Anything else? I'm listening…"
            case .bargeIn: return "Listening… (paused)"
            case .normal: return "Listening…"
            }
        }
        if phase == .idle, let hint { return hint }
        let activeBG = activeBackgroundTasks.count
        let bgSuffix = activeBG > 0 ? " · \(activeBG) in background" : ""
        if phase == .idle, app.talkMode == .pushToTalk { return "Hold to talk" + bgSuffix }
        if phase == .idle, app.micMuted { return "Mic muted · tap to talk" + bgSuffix }
        if phase == .idle { return phase.label + bgSuffix }
        return phase.label
    }

    var activeBackgroundTasks: [BackgroundTask] {
        app.tasks.activeTasks(for: assistant.id)
    }

    var allBackgroundTasks: [BackgroundTask] {
        app.tasks.tasks(for: assistant.id)
    }

    var barBackgroundTasks: [BackgroundTask] {
        app.tasks.barTasks(for: assistant.id, conversationID: conversation.id)
    }

    /// True when the active foreground turn can be detached to finish in the background.
    var canMoveToBackground: Bool {
        app.backgroundProcessing && (phase == .thinking || phase == .responding) && activeTurnHandle != nil
    }

    let assistant: Assistant
    let panel = AppPanelModel()
    private(set) var conversation: Conversation

    @ObservationIgnored private unowned let app: AppModel
    @ObservationIgnored private let context: ModelContext
    @ObservationIgnored private var session: PiSession?
    @ObservationIgnored private var sessionSignature = ""
    @ObservationIgnored private var captureTask: Task<Void, Never>?
    @ObservationIgnored private var runTask: Task<Void, Never>?
    @ObservationIgnored private var pipeline: SpeechPipeline?
    @ObservationIgnored private var loopEnabled = false
    @ObservationIgnored private var sessionSections: [String: String] = [:]
    /// What the assistant last said aloud (for echo rejection).
    @ObservationIgnored private var lastSpokenReply: String?
    /// Phase to restore if a barge-in turns out to be noise.
    @ObservationIgnored private var phaseBeforeBargeIn: Phase?
    /// Whether the current turn was started by voice (follow-up window only after spoken turns).
    @ObservationIgnored private var lastTurnByVoice = false
    @ObservationIgnored private var hintTask: Task<Void, Never>?
    /// The orb (or space bar) is held down for push to talk.
    @ObservationIgnored private var holdActive = false
    /// Builds (or refreshes) the agent session ahead of time, while the user is still talking.
    @ObservationIgnored private var prewarmTask: Task<Void, Never>?
    /// Bumped whenever the session is torn down, so an in-flight build can't resurrect it.
    @ObservationIgnored private var sessionEpoch = 0
    /// Whether the reply that's running should open the follow-up window when it ends.
    @ObservationIgnored private var followUpAfterReply = false
    /// Transcription time of the utterance about to be sent (for `lastTiming`).
    @ObservationIgnored private var pendingTranscribeTime: Duration?
    /// Full unthrottled text of the active stream (so interrupt / echo rejection never miss buffered deltas).
    @ObservationIgnored private var activeStreamText = ""
    /// Cached decoded voice so we don't JSON-decode 1500+ codec tokens on every turn.
    @ObservationIgnored private var cachedVoice: (id: UUID, dataCount: Int, language: String, voice: ReverbVoice?)?
    /// Tracks the live foreground turn so it can be detached cleanly into a background worker mid-flight.
    @ObservationIgnored private var activeTurnHandle: ForegroundTurnHandle?
    /// Queued auto-turn handoff if the user completed a canvas move while the assistant was still speaking.
    @ObservationIgnored private var deferredAutoTurnDocumentID: UUID?
    @ObservationIgnored private let log = Logger(subsystem: "Jarvis", category: "latency")

    @MainActor
    private final class ForegroundTurnHandle {
        let prompt: String
        let title: String
        let kind: BackgroundTask.Kind
        let originatedByVoice: Bool
        let conversationID: UUID
        var session: PiSession?
        var detachedTask: BackgroundTask?

        init(prompt: String, title: String, kind: BackgroundTask.Kind, originatedByVoice: Bool, conversationID: UUID) {
            self.prompt = prompt
            self.title = title
            self.kind = kind
            self.originatedByVoice = originatedByVoice
            self.conversationID = conversationID
        }
    }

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
    var hasMessages: Bool { !conversation.messages.isEmpty }
    var isBusy: Bool { preparingMicrophone || phase != .idle }

    /// A reply is being generated or spoken (possibly paused while a barge-in is checked).
    private var isReplying: Bool {
        [.thinking, .responding, .speaking].contains(phase) || listeningMode == .bargeIn
    }

    // MARK: Lifecycle

    private var isActive: Bool { app.activeConversation === self }

    func activate() {
        panel.attach(to: assistant.id, context: context)
        panel.onDocumentChanged = { [weak self] doc in
            doc?.onAutoTurnTrigger = { [weak self, weak doc] in
                guard let self, let doc else { return }
                self.handleAutoCanvasTurn(for: doc)
            }
        }
        ambientContext = { [weak panel] in panel?.document.map(AppAskBar.requestContext) }
        app.audio.onCaptureEvent = { [weak self] event in self?.handleCapture(event) }
        app.tasks.onTaskStateChanged = { [weak self] task in self?.handleBackgroundTaskChange(task) }
        app.schedules.onSchedulesChanged = { [weak self] in self?.syncLiveSections() }
        prewarmSession()
        _ = deliverCompletedTasksIfReady()
    }

    func deactivate() {
        guard isActive else { return }
        panel.onDocumentChanged = nil
        panel.document?.cancelPendingAutoHandoff()
        deferredAutoTurnDocumentID = nil
        app.tasks.flushUndelivered(forConversation: conversation.id, context: context)
        stopEverything()
        resetSession()
        hintTask?.cancel()
        app.audio.onCaptureEvent = nil
        app.tasks.onTaskStateChanged = nil
        app.schedules.onSchedulesChanged = nil
    }

    func newConversation() {
        guard isActive else { return }
        app.tasks.flushUndelivered(forConversation: conversation.id, context: context)
        stopEverything()
        resetSession()
        if conversation.messages.isEmpty { return }
        let fresh = Conversation(assistant: assistant)
        context.insert(fresh)
        conversation = fresh
        try? context.save()
    }

    func open(_ conversation: Conversation) {
        guard isActive, conversation.id != self.conversation.id else { return }
        app.tasks.flushUndelivered(forConversation: self.conversation.id, context: context)
        stopEverything()
        resetSession()
        self.conversation = conversation
        for task in app.tasks.tasks(for: assistant.id) where task.conversationID == conversation.id && task.isDelivered {
            app.tasks.markRead(task.id)
        }
        _ = deliverCompletedTasksIfReady()
    }

    private func resetSession() {
        sessionEpoch += 1
        prewarmTask?.cancel()
        prewarmTask = nil
        session?.close()
        session = nil
        sessionSignature = ""
    }

    /// Gets the agent session ready (Pi, model list, MCP sign-ins and connections) in the background,
    /// so sending a request doesn't wait for it.
    private func prewarmSession() {
        guard prewarmTask == nil, app.auth.isSignedIn, !isReplying else { return }
        let epoch = sessionEpoch
        prewarmTask = Task { [weak self] in
            _ = try? await self?.ensureSession(pendingUserMessage: false)
            if let self, self.sessionEpoch == epoch { self.prewarmTask = nil }
        }
    }

    // MARK: Voice input

    /// Main orb action: start listening, stop & send, or interrupt the assistant.
    func primaryAction() {
        guard isActive else { return }
        if app.talkMode == .pushToTalk {
            pushToTalkTap()
            return
        }
        // Tapping the orb is an explicit request to talk, so it lifts a mute.
        if app.micMuted { setMicMuted(false) }
        switch phase {
        case .idle: startListening(handsFreeLoop: app.handsFree)
        case .listening: finishListening()
        case .transcribing: break
        case .thinking, .responding, .speaking:
            queue.removeAll()
            interrupt()
            startListening(handsFreeLoop: app.handsFree)
        }
    }

    /// Push-to-talk mode: a tap stops a reply; talking needs a hold. VoiceOver users tap once to
    /// start and again to send, since holding is awkward with a screen reader.
    private func pushToTalkTap() {
        switch phase {
        case .idle:
            if UIAccessibility.isVoiceOverRunning { holdToTalkBegan() } else { showHint("Hold the orb to talk") }
        case .listening:
            if isPushToTalk { holdToTalkEnded() } else { cancelListening() }
        case .transcribing:
            break
        case .thinking, .responding, .speaking:
            stopEverything()
        }
    }

    /// Orb / space bar pressed: listen until released. Over a reply, the reply pauses while you talk;
    /// on release it's handled like a barge-in (stop, queue, or interrupt and send).
    func holdToTalkBegan() {
        guard isActive else { return }
        holdActive = true
        if app.micMuted { setMicMuted(false) }
        switch phase {
        case .idle:
            startListening(handsFreeLoop: app.handsFree, pushToTalk: true)
        case .listening:
            // Already listening (follow-up window, hands-free or a barge-in check): keep it open until release.
            isPushToTalk = true
            if listeningMode == .followUp { listeningMode = .normal }
        case .thinking, .responding, .speaking:
            if app.speech.isReady, Self.microphoneGranted {
                beginSoftBargeIn(pushToTalk: true)
            } else {
                queue.removeAll()
                interrupt()
                startListening(handsFreeLoop: false, pushToTalk: true)
            }
        case .transcribing:
            holdActive = false
        }
    }

    /// Orb / space bar released: send what was said.
    func holdToTalkEnded() {
        guard isActive else { return }
        holdActive = false
        if phase == .listening, isPushToTalk { finishListening() }
    }

    /// Mutes or unmutes the microphone. Muted, the reply keeps playing and nothing heard can
    /// interrupt it; the mic doesn't reopen until you tap or hold the orb (or unmute).
    func setMicMuted(_ muted: Bool) {
        guard isActive, app.micMuted != muted else { return }
        app.micMuted = muted
        app.audio.setInputMuted(muted)
        if muted {
            if phase != .transcribing { cancelCaptureTask() }
            if phase == .listening {
                if listeningMode == .bargeIn {
                    resumeAfterFalseBargeIn()
                } else {
                    app.audio.cancelCapture()
                    isPushToTalk = false
                    holdActive = false
                    listeningMode = .normal
                    phase = .idle
                }
            }
            app.audio.setBargeInMonitoring(false)
        } else if isReplying, listeningMode != .bargeIn {
            enableBargeIn()
        } else if phase == .idle, app.talkMode == .handsFree {
            startListening(handsFreeLoop: true)
        }
    }

    /// Whether the mic may open without the user asking (hands-free loop, follow-up window, barge-in).
    static func mayListenUnprompted(mode: TalkMode, muted: Bool) -> Bool {
        !muted && mode != .pushToTalk
    }

    private var mayListenUnprompted: Bool { Self.mayListenUnprompted(mode: app.talkMode, muted: app.micMuted) }

    /// What happens when a reply ends and nothing is queued.
    enum AfterReply: Equatable { case stayIdle, listen, followUpWindow }

    static func afterReply(mode: TalkMode, muted: Bool, followUpWindow: Bool, spokenVoiceTurn: Bool) -> AfterReply {
        guard mayListenUnprompted(mode: mode, muted: muted) else { return .stayIdle }
        if mode == .handsFree { return .listen }
        return followUpWindow && spokenVoiceTurn ? .followUpWindow : .stayIdle
    }

    func startListening(handsFreeLoop: Bool, pushToTalk: Bool = false, mode: ListeningMode = .normal) {
        guard isActive else { return }
        errorMessage = nil
        loopEnabled = handsFreeLoop
        guard app.speech.isReady || app.speech.isInstalled(app.speech.selectedVariant) else {
            errorMessage = "Download a speech recognition model in Settings → On-device models to talk. You can still type below."
            return
        }
        // A follow-up window closes quietly after a few seconds of silence; other turns time out
        // after a minute so the mic never stays open forever.
        isPushToTalk = pushToTalk
        let noSpeech: TimeInterval? = pushToTalk ? nil : (mode == .followUp ? 7 : 60)
        cancelCaptureTask()
        preparingMicrophone = true
        captureTask = Task {
            let granted = await Self.requestMicrophone()
            guard !Task.isCancelled else { return }
            guard granted else {
                preparingMicrophone = false
                isPushToTalk = false
                errorMessage = SpeechError.microphoneDenied.localizedDescription
                return
            }
            if !app.speech.isReady { await app.speech.prepare() }
            guard !Task.isCancelled else { return }
            preparingMicrophone = false
            do {
                pipeline?.cancel()
                app.audio.stopPlayback()
                app.audio.setBargeInMonitoring(false)
                try app.audio.beginCapture(silenceTimeout: pushToTalk ? nil : app.silenceTimeout, noSpeechTimeout: noSpeech)
                listeningMode = mode
                phase = .listening
                prewarmSession()
                // The hold ended while the mic was still starting up.
                if pushToTalk, !holdActive { finishListening() }
            } catch {
                isPushToTalk = false
                errorMessage = "Couldn't start the microphone: \(error.localizedDescription)"
                phase = .idle
            }
        }
    }

    private func cancelCaptureTask() {
        captureTask?.cancel()
        captureTask = nil
        preparingMicrophone = false
    }

    func finishListening() {
        guard phase == .listening else { return }
        isPushToTalk = false
        let mode = listeningMode
        let samples = app.audio.endCapture()
        let voiced = app.audio.capturedVoicedSeconds
        // Skip Whisper neural inference when the capture is too short for a real utterance.
        if samples.count <= Int(16_000 * 0.3) {
            rejected(.empty, mode: mode)
            return
        }
        if mode != .followUp && voiced < 0.3 {
            rejected(.tooShort, mode: mode)
            return
        }
        let currentReply = activeStreamText.isEmpty ? streamingText : activeStreamText
        let echoReference = [lastSpokenReply, currentReply].compactMap { $0 }.joined(separator: " ")
        phase = mode == .bargeIn ? .listening : .transcribing
        if mode != .bargeIn { listeningMode = .normal }
        let speechEnded = ContinuousClock.now
        cancelCaptureTask()
        captureTask = Task {
            do {
                let heard = try await app.speech.transcribeDetailed(samples)
                guard !Task.isCancelled else { return }
                let transcribeTime = ContinuousClock.now - speechEnded
                let verdict = UtteranceFilter.evaluate(
                    .init(text: heard.text, voicedSeconds: voiced, avgLogprob: heard.avgLogprob, noSpeechProb: heard.noSpeechProb),
                    lastAssistantReply: echoReference.isEmpty ? nil : echoReference)
                switch verdict {
                case .accept(let text):
                    if mode == .bargeIn {
                        if Self.isStopCommand(text, assistantName: assistant.name) {
                            stopReplyByVoice()
                            return
                        }
                        if app.queueTalkOver {
                            // Don't cut the reply off: line the request up and let the reply carry on.
                            queue.append(QueuedTurn(text: text, byVoice: true))
                            resumeAfterFalseBargeIn()
                            return
                        }
                        listeningMode = .normal
                        interrupt()
                    }
                    lastTurnByVoice = true
                    pendingTranscribeTime = transcribeTime
                    send(text)
                case .reject(let reason):
                    rejected(reason, mode: mode)
                }
            } catch {
                guard !Task.isCancelled else { return }
                listeningMode = .normal
                errorMessage = error.localizedDescription
                phase = .idle
            }
        }
    }

    /// Something was heard but it isn't a request: keep the conversation where it was.
    private func rejected(_ reason: UtteranceFilter.Reason, mode: ListeningMode) {
        switch mode {
        case .bargeIn:
            resumeAfterFalseBargeIn()
        case .followUp:
            phase = .idle
            listeningMode = .normal
            if reason != .empty && reason != .echo, mayListenUnprompted { startListening(handsFreeLoop: false, mode: .followUp) }
        case .normal:
            listeningMode = .normal
            if loopEnabled, mayListenUnprompted {
                startListening(handsFreeLoop: true)
            } else {
                phase = .idle
                if reason != .echo { showHint("Didn't catch that — tap to try again.") }
            }
        }
    }

    func cancelListening() {
        guard isActive else { return }
        cancelCaptureTask()
        if listeningMode == .bargeIn { resumeAfterFalseBargeIn(); return }
        app.audio.cancelCapture()
        isPushToTalk = false
        holdActive = false
        loopEnabled = false
        listeningMode = .normal
        phase = .idle
        _ = deliverCompletedTasksIfReady()
    }

    private func handleCapture(_ event: CaptureProcessor.Event) {
        switch event {
        case .endOfSpeech:
            if phase == .listening, !isPushToTalk { finishListening() }
        case .maxDurationReached:
            if phase == .listening { finishListening() }
        case .noSpeech:
            guard phase == .listening, !isPushToTalk else { return }
            if listeningMode == .bargeIn {
                resumeAfterFalseBargeIn()
            } else {
                // Follow-up window (or a long silence) closed: go quiet without fuss.
                app.audio.cancelCapture()
                loopEnabled = false
                listeningMode = .normal
                phase = .idle
                _ = deliverCompletedTasksIfReady()
            }
        case .bargeIn:
            let replying = phase == .speaking || phase == .responding || (phase == .thinking && app.queueTalkOver)
            if replying, listeningMode != .bargeIn, mayListenUnprompted { beginSoftBargeIn() }
        case .speechStarted:
            break
        }
    }

    /// The user seems to be talking over the reply: pause it and listen. If what we hear is a real
    /// request we interrupt; if it's noise, a cough or our own voice, the reply simply resumes.
    private func beginSoftBargeIn(pushToTalk: Bool = false) {
        phaseBeforeBargeIn = phase
        app.audio.pausePlayback()
        do {
            // Push to talk: no end-of-speech or silence cut-off; release decides.
            try app.audio.beginCapture(silenceTimeout: pushToTalk ? nil : min(app.silenceTimeout, 0.9),
                                       noSpeechTimeout: pushToTalk ? nil : 1.6)
            isPushToTalk = pushToTalk
            listeningMode = .bargeIn
            phase = .listening
        } catch {
            app.audio.resumePlayback()
            enableBargeIn()
        }
    }

    private func resumeAfterFalseBargeIn() {
        if app.audio.isCapturing { app.audio.cancelCapture() }
        isPushToTalk = false
        listeningMode = .normal
        let restored = phaseBeforeBargeIn ?? .speaking
        phaseBeforeBargeIn = nil
        app.audio.resumePlayback()
        if restored == .idle {
            // The reply finished while we were checking: carry on as if it had just ended.
            app.audio.setBargeInMonitoring(false)
            continueAfterReply()
        } else {
            phase = restored
            enableBargeIn()
        }
    }

    /// "Stop" / "never mind" said over a reply: cut it off (and drop the queue) without sending anything.
    private func stopReplyByVoice() {
        listeningMode = .normal
        queue.removeAll()
        interrupt()
        guard mayListenUnprompted else { return }
        startListening(handsFreeLoop: loopEnabled, mode: loopEnabled ? .normal : .followUp)
    }

    /// The reply is done: send the next queued request, deliver any completed background task,
    /// or open the mic for the next turn.
    private func continueAfterReply() {
        phase = .idle
        if !queue.isEmpty {
            let next = queue.removeFirst()
            lastTurnByVoice = next.byVoice
            send(next.text)
            return
        }
        if deliverCompletedTasksIfReady() {
            return
        }
        if let pendingDocID = deferredAutoTurnDocumentID {
            deferredAutoTurnDocumentID = nil
            if let doc = panel.document, doc.id == pendingDocID, doc.autoHandoff, doc.hasPendingUserMove {
                sendCanvasTurnHandoff(for: doc)
                return
            }
        }
        let mode: TalkMode = loopEnabled ? .handsFree : (app.talkMode == .handsFree ? .tap : app.talkMode)
        switch Self.afterReply(mode: mode, muted: app.micMuted, followUpWindow: app.followUpWindow,
                               spokenVoiceTurn: followUpAfterReply) {
        case .listen: startListening(handsFreeLoop: true)
        case .followUpWindow: startListening(handsFreeLoop: false, mode: .followUp)
        case .stayIdle: break
        }
    }

    // MARK: Queue

    /// Drops a queued request.
    func removeQueued(_ id: QueuedTurn.ID) {
        queue.removeAll { $0.id == id }
    }

    /// Sends a queued request right away, cutting off the current reply.
    func sendQueuedNow(_ id: QueuedTurn.ID) {
        guard isActive else { return }
        guard let index = queue.firstIndex(where: { $0.id == id }) else { return }
        let turn = queue.remove(at: index)
        if phase == .listening { app.audio.cancelCapture(); listeningMode = .normal }
        if phase != .idle { interrupt() }
        lastTurnByVoice = turn.byVoice
        send(turn.text)
    }

    private static let stopPhrases: Set<String> = [
        "stop", "stop it", "stop talking", "stop that", "cancel", "cancel that", "never mind", "nevermind",
        "wait", "wait wait", "hold on", "hang on", "be quiet", "quiet", "shut up", "shush", "enough",
        "that's enough", "thats enough", "pause", "no stop", "ok stop", "okay stop",
    ]

    /// Short commands that mean "stop talking" rather than a new request.
    static func isStopCommand(_ text: String, assistantName: String) -> Bool {
        var words = UtteranceFilter.normalize(text).split(separator: " ").map(String.init)
        let name = UtteranceFilter.normalize(assistantName)
        while let first = words.first, ["hey", "ok", "okay", name].contains(first) { words.removeFirst() }
        while let last = words.last, ["please", "now", name].contains(last) { words.removeLast() }
        let phrase = words.joined(separator: " ")
        return stopPhrases.contains(phrase)
    }

    /// Phase changes from the reply task; while a barge-in is being checked they're deferred.
    private func setReplyPhase(_ newPhase: Phase) {
        if listeningMode == .bargeIn { phaseBeforeBargeIn = newPhase } else { phase = newPhase }
    }

    private func showHint(_ text: String) {
        hint = text
        hintTask?.cancel()
        hintTask = Task {
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled else { return }
            hint = nil
        }
    }

    // MARK: Sending

    func sendDraft() {
        guard isActive else { return }
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        draft = ""
        if app.queueTalkOver, isReplying {
            queue.append(QueuedTurn(text: text, byVoice: false))
            return
        }
        loopEnabled = false
        lastTurnByVoice = false
        if phase == .listening { app.audio.cancelCapture(); listeningMode = .normal; phase = .idle }
        if phase != .idle { interrupt() }
        send(text)
    }

    /// Sends an article from the share sheet in a fresh conversation.
    func receiveShared(_ article: SharedArticle) {
        guard isActive else { return }
        stopEverything()
        if !conversation.messages.isEmpty { newConversation() }
        lastTurnByVoice = false
        send(article.request, article: article)
    }

    /// Hidden context for the next request: what the user is looking at (shown as `label`).
    struct RequestContext {
        var note: String
        var label: String
    }

    /// Context attached to every request while set (e.g. the app on screen), including spoken ones.
    @ObservationIgnored var ambientContext: (@MainActor () -> RequestContext?)?

    /// Hands the current turn in an open canvas app back to the assistant (for back-and-forth games
    /// or collaborative WebMCP apps). Speaks the reply when voice is enabled without reopening the mic.
    func sendCanvasTurnHandoff(for document: CanvasDocument) {
        guard isActive, panel.document === document else { return }
        deferredAutoTurnDocumentID = nil
        let contextPayload = AppAskBar.requestContext(document)
        let prompt: String
        if let activity = document.latestUserActivity, document.hasPendingUserMove {
            prompt = "I'm done with my move in \(document.app.name) (\(activity.summary)). Inspect the current state with WebMCP and take your turn."
        } else {
            prompt = "It's your turn in \(document.app.name). Inspect the current state with WebMCP and make your move."
        }
        document.markTurnHandedOff()
        loopEnabled = false
        lastTurnByVoice = false
        if phase == .listening {
            cancelCaptureTask()
            app.audio.cancelCapture()
            listeningMode = .normal
            phase = .idle
        }
        if phase != .idle { interrupt() }
        send(prompt, requestContext: contextPayload)
    }

    private func handleAutoCanvasTurn(for document: CanvasDocument) {
        guard isActive, panel.document === document, document.autoHandoff, document.hasPendingUserMove else { return }
        let canSendImmediately = !preparingMicrophone && queue.isEmpty && (
            phase == .idle ||
            (phase == .listening && !isPushToTalk && listeningMode == .followUp
             && !app.audio.hasDetectedSpeech && app.audio.capturedVoicedSeconds < 0.15)
        )
        if canSendImmediately {
            sendCanvasTurnHandoff(for: document)
        } else {
            deferredAutoTurnDocumentID = document.id
        }
    }

    func send(_ text: String, article: SharedArticle? = nil, requestContext: RequestContext? = nil) {
        guard isActive else { return }
        cancelCaptureTask()
        if isReplying { interrupt() }
        if app.audio.isCapturing { app.audio.cancelCapture() }
        listeningMode = .normal
        app.audio.stopPlayback()
        let requestContext = requestContext ?? ambientContext?()
        panel.document?.markTurnSentByConversation()
        deferredAutoTurnDocumentID = nil
        errorMessage = nil
        hint = nil
        lastUserText = text
        let userMessage = ChatMessage(role: "user", text: text)
        if let article {
            userMessage.attachmentTitle = article.displayTitle
            userMessage.attachmentURL = article.url
            var body = article.text
            if !article.selection.isEmpty {
                body = "Highlighted by the user:\n\(article.selection)" + (body.isEmpty ? "" : "\n\nFull text:\n\(body)")
            }
            userMessage.attachmentText = body
        }
        if let requestContext {
            userMessage.contextNote = requestContext.note
            userMessage.contextLabel = requestContext.label
        }
        let prompt = userMessage.agentText(articleLimit: 40_000)
        userMessage.conversation = conversation
        context.insert(userMessage)
        if conversation.messages.count <= 1 {
            conversation.title = Self.title(from: article.map { $0.displayTitle } ?? text)
        }
        conversation.updatedAt = Date()
        try? context.save()

        phase = .thinking
        streamingText = ""
        activeStreamText = ""
        tools = []
        streamingFileIDs = []
        streamingAppIDs = []
        currentToolContext = []
        let speak = app.speakResponses
        let voiceProfile = currentVoice()
        let language = voiceProfile?.language ?? "en"
        let reverbVoice = speak ? decodedVoice(for: voiceProfile) : nil
        let pipeline = speak ? SpeechPipeline(voiceService: app.voices, voice: reverbVoice, language: language) : nil
        self.pipeline = pipeline
        followUpAfterReply = lastTurnByVoice && pipeline != nil

        // Timing: everything is measured from the moment the request is sent.
        let started = ContinuousClock.now
        lastTiming = TurnTiming(transcribe: pendingTranscribeTime)
        pendingTranscribeTime = nil
        pipeline?.onFirstAudio = { [weak self] in self?.lastTiming?.firstAudio = ContinuousClock.now - started }
        // In queue mode the mic listens while the model thinks, so the next request can be lined up.
        if app.queueTalkOver { enableBargeIn() }

        let handle = ForegroundTurnHandle(
            prompt: prompt,
            title: Self.title(from: article.map { $0.displayTitle } ?? text),
            kind: BackgroundTask.inferredKind(from: text),
            originatedByVoice: lastTurnByVoice,
            conversationID: conversation.id
        )
        activeTurnHandle = handle

        runTask = Task {
            var fullText = ""
            var usedTools: [String] = []
            var failure: String?
            var lastUIUpdate: ContinuousClock.Instant?
            var pendingFlushTask: Task<Void, Never>?
            defer { pendingFlushTask?.cancel() }
            do {
                // A session build started while the user was talking: let it finish rather than racing it.
                if let warm = prewarmTask { await warm.value }
                try Task.checkCancellation()
                let session = try await ensureSession(pendingUserMessage: true)
                try Task.checkCancellation()
                handle.session = session
                lastTiming?.prepare = ContinuousClock.now - started
                for try await event in session.send(prompt) {
                    if Task.isCancelled { break }
                    if let bgTask = handle.detachedTask {
                        switch event {
                        case .textDelta(let delta):
                            fullText += delta
                            bgTask.activityText = "Wrapping up…"
                            let now = ContinuousClock.now
                            if lastUIUpdate == nil || (now - lastUIUpdate!) >= .milliseconds(80) {
                                bgTask.streamingText = fullText
                                lastUIUpdate = now
                            }
                        case .thinking:
                            if !bgTask.tools.contains(where: \.isRunning) { bgTask.activityText = "Thinking…" }
                        case .toolPreparing(let name):
                            bgTask.activityText = BackgroundTask.preparingLabel(for: name)
                        case .toolStarted(let id, let name):
                            bgTask.tools.append(ToolActivity(id: id, name: name, isRunning: true, isError: false))
                            bgTask.activityText = BackgroundTask.runningLabel(for: name)
                            if !fullText.isEmpty && !fullText.hasSuffix("\n") { fullText += "\n\n" }
                        case .toolFinished(let id, let name, let output, let isError):
                            if let i = bgTask.tools.firstIndex(where: { $0.id == id }) {
                                bgTask.tools[i].isRunning = false
                                bgTask.tools[i].isError = isError
                            }
                            if !isError {
                                bgTask.recordToolContext(name: name, output: output)
                                if name == "create_html_file" {
                                    for fid in GeneratedFiles.ids(inToolOutput: output) where !bgTask.fileIDs.contains(fid) {
                                        bgTask.fileIDs.append(fid)
                                    }
                                }
                                if ["create_app", "update_app", "revert_app"].contains(name) {
                                    for aid in AppsToolbox.ids(inToolOutput: output) where !bgTask.appIDs.contains(aid) {
                                        bgTask.appIDs.append(aid)
                                    }
                                }
                            }
                            if !bgTask.tools.contains(where: \.isRunning) {
                                bgTask.activityText = bgTask.kind.activeVerb
                            }
                        case .agentEnd:
                            break
                        case .error(let message):
                            failure = message
                        }
                        continue
                    }
                    switch event {
                    case .textDelta(let delta):
                        if lastTiming?.firstText == nil { lastTiming?.firstText = ContinuousClock.now - started }
                        if phase == .thinking || phaseBeforeBargeIn == .thinking { setReplyPhase(.responding); enableBargeIn() }
                        fullText += delta
                        activeStreamText = fullText
                        pipeline?.feed(delta)
                        // Coalesce UI text updates to ~30 fps so fast token streams don't thrash SwiftUI layout.
                        let now = ContinuousClock.now
                        if lastUIUpdate == nil || (now - lastUIUpdate!) >= .milliseconds(33) {
                            pendingFlushTask?.cancel()
                            pendingFlushTask = nil
                            streamingText = fullText
                            lastUIUpdate = now
                        } else if pendingFlushTask == nil {
                            pendingFlushTask = Task { [weak self = self] in
                                try? await Task.sleep(for: .milliseconds(33))
                                guard let self, !Task.isCancelled, !self.activeStreamText.isEmpty else { return }
                                self.streamingText = self.activeStreamText
                            }
                        }
                    case .thinking, .toolPreparing:
                        break
                    case .toolStarted(let id, let name):
                        tools.append(ToolActivity(id: id, name: name, isRunning: true, isError: false))
                        if !usedTools.contains(name) { usedTools.append(name) }
                        if !fullText.isEmpty && !fullText.hasSuffix("\n") {
                            fullText += "\n\n"
                            activeStreamText = fullText
                            pipeline?.feed("\n")
                        }
                        if streamingText != fullText {
                            pendingFlushTask?.cancel()
                            pendingFlushTask = nil
                            streamingText = fullText
                            lastUIUpdate = ContinuousClock.now
                        }
                    case .toolFinished(let id, let name, let output, let isError):
                        if let i = tools.firstIndex(where: { $0.id == id }) {
                            tools[i].isRunning = false
                            tools[i].isError = isError
                        }
                        if !isError {
                            recordToolContext(name: name, output: output)
                            if name == "create_html_file" { streamingFileIDs += GeneratedFiles.ids(inToolOutput: output) }
                            if ["create_app", "update_app", "revert_app"].contains(name) {
                                for id in AppsToolbox.ids(inToolOutput: output) where !streamingAppIDs.contains(id) {
                                    streamingAppIDs.append(id)
                                }
                            }
                        }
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

            pendingFlushTask?.cancel()
            pendingFlushTask = nil
            if let bgTask = handle.detachedTask {
                app.tasks.finishDetached(bgTask, fullText: fullText, failure: failure, wasCancelled: Task.isCancelled,
                                         app: app, context: context)
                return
            }
            if activeTurnHandle === handle { activeTurnHandle = nil }
            guard !Task.isCancelled, pipeline?.isCancelled != true else { return }
            let trimmed = fullText.trimmingCharacters(in: .whitespacesAndNewlines)
            // On interrupt, `interrupt()` already persisted the partial reply.
            if !trimmed.isEmpty {
                let reply = ChatMessage(role: "assistant", text: trimmed, toolCalls: usedTools)
                reply.toolContext = currentToolContext.joined(separator: "\n")
                reply.fileIDs = streamingFileIDs
                reply.appIDs = streamingAppIDs
                reply.conversation = conversation
                context.insert(reply)
                conversation.updatedAt = Date()
                try? context.save()
            }
            activeStreamText = ""
            streamingText = ""
            if let timing = lastTiming { log.info("turn timing: \(timing.summary, privacy: .public)") }
            if let failure {
                errorMessage = Self.friendlyError(failure)
                pipeline?.cancel()
                app.audio.setBargeInMonitoring(false)
                if listeningMode == .bargeIn { app.audio.cancelCapture(); phaseBeforeBargeIn = nil }
                listeningMode = .normal
                phase = .idle
                _ = deliverCompletedTasksIfReady()
                return
            }
            if let pipeline {
                pipeline.finish()
                speakingText = trimmed
                setReplyPhase(.speaking)
                enableBargeIn()
                await pipeline.waitUntilDone()
                guard !pipeline.isCancelled, !Task.isCancelled else { return }
                lastSpokenReply = trimmed
            }
            // A barge-in check might still be listening; let it decide what happens next.
            guard listeningMode != .bargeIn else { phaseBeforeBargeIn = .idle; return }
            app.audio.setBargeInMonitoring(false)
            continueAfterReply()
        }
    }

    @ObservationIgnored private var currentToolContext: [String] = []

    /// Keeps a compact copy of each tool result so follow-ups survive a session rebuild.
    private func recordToolContext(name: String, output: String) {
        let compact = output.replacingOccurrences(of: "\n\n", with: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !compact.isEmpty else { return }
        let used = currentToolContext.reduce(0) { $0 + $1.count }
        guard used < 3_000 else { return }
        currentToolContext.append("• \(name): \(compact.prefix(min(900, 3_000 - used)))")
    }

    private func enableBargeIn() {
        #if targetEnvironment(simulator)
        app.audio.setBargeInMonitoring(false)
        #else
        app.audio.setBargeInMonitoring(app.bargeIn && app.speakResponses && mayListenUnprompted)
        #endif
    }

    /// Stops the current foreground reply (text + audio) but keeps the conversation and any
    /// running background tasks alive.
    func interrupt() {
        guard isActive else { return }
        activeTurnHandle = nil
        speakingMessageID = nil
        runTask?.cancel()
        runTask = nil
        session?.abort()
        pipeline?.cancel()
        pipeline = nil
        phaseBeforeBargeIn = nil
        app.audio.setBargeInMonitoring(false)
        let partialText = activeStreamText.isEmpty ? streamingText : activeStreamText
        if !partialText.isEmpty {
            let partial = ChatMessage(role: "assistant", text: partialText.trimmingCharacters(in: .whitespacesAndNewlines) + " …")
            partial.wasInterrupted = true
            partial.fileIDs = streamingFileIDs
            partial.appIDs = streamingAppIDs
            partial.toolContext = currentToolContext.joined(separator: "\n")
            partial.conversation = conversation
            context.insert(partial)
            try? context.save()
            lastSpokenReply = partialText
        }
        activeStreamText = ""
        streamingText = ""
        tools = tools.map { var t = $0; t.isRunning = false; return t }
        phase = .idle
    }

    func stopEverything() {
        guard isActive else { return }
        cancelCaptureTask()
        holdActive = false
        isPushToTalk = false
        loopEnabled = false
        queue.removeAll()
        if app.audio.isCapturing { app.audio.cancelCapture() }
        listeningMode = .normal
        interrupt()
        app.audio.stopPlayback()
        app.audio.releaseSession()
    }

    // MARK: Background tasks

    /// Detaches the in-flight foreground turn into a background worker so the user can talk
    /// immediately (or run a queued request right away) while the work finishes in parallel.
    func moveCurrentTurnToBackground() {
        guard isActive, canMoveToBackground, let handle = activeTurnHandle else { return }
        activeTurnHandle = nil
        pipeline?.cancel()
        pipeline = nil
        app.audio.setBargeInMonitoring(false)
        if listeningMode == .bargeIn {
            app.audio.cancelCapture()
            phaseBeforeBargeIn = nil
            listeningMode = .normal
        }

        let detachedRunTask = runTask
        let detachedSession = handle.session
        let partialText = activeStreamText.isEmpty ? streamingText : activeStreamText
        let copiedTools = tools
        let copiedFiles = streamingFileIDs
        let copiedApps = streamingAppIDs
        let copiedToolContext = currentToolContext

        runTask = nil
        activeStreamText = ""
        streamingText = ""
        tools = []
        streamingFileIDs = []
        streamingAppIDs = []
        currentToolContext = []
        phase = .idle

        if let detachedSession, let detachedRunTask {
            // Keep the live session running inside BackgroundTaskManager; start a fresh one for foreground.
            if session === detachedSession {
                session = nil
                sessionSignature = ""
                sessionEpoch += 1
            }
            let bgTask = BackgroundTask(
                title: handle.title,
                prompt: handle.prompt,
                kind: handle.kind,
                assistant: assistant,
                conversationID: handle.conversationID,
                originatedByVoice: handle.originatedByVoice,
                wasDetachedFromForeground: true
            )
            bgTask.tools = copiedTools
            bgTask.streamingText = partialText
            bgTask.fileIDs = copiedFiles
            bgTask.appIDs = copiedApps
            bgTask.toolContext = copiedToolContext
            bgTask.activityText = copiedTools.last(where: \.isRunning)
                .map { BackgroundTask.runningLabel(for: $0.name) } ?? bgTask.kind.activeVerb
            handle.detachedTask = bgTask
            app.tasks.registerDetached(bgTask, runner: detachedRunTask, session: detachedSession)
            prewarmSession()
        } else {
            // Still preparing the session before streaming started: enqueue cleanly as a new background worker.
            detachedRunTask?.cancel()
            app.tasks.enqueue(
                title: handle.title,
                prompt: handle.prompt,
                kind: handle.kind,
                assistant: assistant,
                conversationID: handle.conversationID,
                originatedByVoice: handle.originatedByVoice,
                recentHistory: recentWorkerHistory(),
                openAppContext: nil,
                app: app,
                context: context
            )
        }

        if !queue.isEmpty {
            let next = queue.removeFirst()
            lastTurnByVoice = next.byVoice
            send(next.text)
        } else {
            showHint("Continuing in background — go ahead.")
        }
    }

    private func handleBackgroundTaskChange(_ task: BackgroundTask) {
        guard isActive, task.assistantID == assistant.id else { return }
        syncLiveSections()
        if task.conversationID == conversation.id, task.status.isDeliverable, !task.isDelivered {
            _ = deliverCompletedTasksIfReady()
        }
    }

    /// True when we can deliver a finished background task right now without cutting off the user.
    private var canDeliverBackgroundTaskNow: Bool {
        guard isActive, !preparingMicrophone, queue.isEmpty else { return false }
        if phase == .idle { return true }
        // In hands-free or follow-up waiting mode, interrupt silent listening if the user hasn't started talking yet.
        if phase == .listening,
           !isPushToTalk,
           listeningMode != .bargeIn,
           !app.audio.hasDetectedSpeech,
           app.audio.capturedVoicedSeconds < 0.15 {
            return true
        }
        return false
    }

    /// Delivers the next completed/failed background task for this conversation if foreground is ready.
    /// Returns `true` if a spoken announcement started (so callers shouldn't open the mic yet).
    @discardableResult
    func deliverCompletedTasksIfReady() -> Bool {
        guard canDeliverBackgroundTaskNow else { return false }
        guard let task = app.tasks.undeliveredTasks(forConversation: conversation.id).first else { return false }

        let wasSilentListening = (phase == .listening)
        let wasFollowUpListening = (phase == .listening && listeningMode == .followUp)
        let wasHandsFreeLoop = loopEnabled

        if wasSilentListening {
            cancelCaptureTask()
            if app.audio.isCapturing { app.audio.cancelCapture() }
            listeningMode = .normal
            phase = .idle
        }

        let savedMessage = app.tasks.persistIfNeeded(task, into: conversation, context: context)
        app.tasks.markRead(task.id)
        if let appID = task.appIDs.last {
            deliveredAppEvent = DeliveredAppEvent(shortID: appID)
        }
        syncLiveSections()

        let spokenText = (savedMessage?.text ?? task.resultText).trimmingCharacters(in: .whitespacesAndNewlines)
        guard (app.speakResponses || task.speakOnDelivery), !spokenText.isEmpty else {
            // Silent mode: drain any additional finished tasks immediately, then restore listening if needed.
            if !app.tasks.undeliveredTasks(forConversation: conversation.id).isEmpty {
                return deliverCompletedTasksIfReady()
            }
            if wasSilentListening {
                startListening(handsFreeLoop: wasHandsFreeLoop, mode: wasFollowUpListening ? .followUp : .normal)
            }
            return false
        }

        speakingMessageID = savedMessage?.id
        speakingText = spokenText
        followUpAfterReply = wasFollowUpListening || task.originatedByVoice || task.speakOnDelivery || lastTurnByVoice
        loopEnabled = wasHandsFreeLoop
        phase = .speaking
        enableBargeIn()

        runTask = Task { [weak self] in
            guard let self else { return }
            await self.app.voices.ensureReadyIfInstalled()
            guard !Task.isCancelled else { return }
            let voiceProfile = self.currentVoice()
            let language = voiceProfile?.language ?? "en"
            let reverbVoice = self.decodedVoice(for: voiceProfile)
            let pipeline = SpeechPipeline(voiceService: self.app.voices, voice: reverbVoice, language: language)
            self.pipeline = pipeline
            pipeline.feed(spokenText)
            pipeline.finish()
            await pipeline.waitUntilDone()
            guard !pipeline.isCancelled, !Task.isCancelled else { return }
            self.speakingMessageID = nil
            self.lastSpokenReply = spokenText
            guard self.listeningMode != .bargeIn else {
                self.phaseBeforeBargeIn = .idle
                return
            }
            self.app.audio.setBargeInMonitoring(false)
            self.continueAfterReply()
        }
        return true
    }

    /// Reads a saved assistant response aloud in this assistant's assigned voice (used when opening
    /// a notification or deep link straight to an agent's update).
    func speakResponseFromDeepLink(messageID: UUID? = nil) {
        guard isActive else { return }
        let ordered = conversation.orderedMessages
        let target: ChatMessage? = if let messageID {
            ordered.first(where: { $0.id == messageID }) ?? ordered.last(where: { !$0.isUser })
        } else {
            ordered.last(where: { !$0.isUser })
        }
        guard let target else { return }
        let spokenText = target.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !spokenText.isEmpty else { return }

        cancelCaptureTask()
        if app.audio.isCapturing { app.audio.cancelCapture() }
        if isReplying { interrupt() }
        listeningMode = .normal
        app.audio.stopPlayback()

        speakingMessageID = target.id
        speakingText = spokenText
        followUpAfterReply = true
        phase = .speaking
        enableBargeIn()

        runTask = Task { [weak self] in
            guard let self else { return }
            // On cold launch from a notification tap, wait briefly for Reverb so the assistant's real voice is used.
            await self.app.voices.ensureReadyIfInstalled()
            guard !Task.isCancelled else { return }
            let voiceProfile = self.currentVoice()
            let language = voiceProfile?.language ?? "en"
            let reverbVoice = self.decodedVoice(for: voiceProfile)
            let pipeline = SpeechPipeline(voiceService: self.app.voices, voice: reverbVoice, language: language)
            self.pipeline = pipeline
            pipeline.feed(spokenText)
            pipeline.finish()
            await pipeline.waitUntilDone()
            guard !pipeline.isCancelled, !Task.isCancelled else { return }
            self.speakingMessageID = nil
            self.lastSpokenReply = spokenText
            guard self.listeningMode != .bargeIn else {
                self.phaseBeforeBargeIn = .idle
                return
            }
            self.app.audio.setBargeInMonitoring(false)
            self.continueAfterReply()
        }
    }

    private func syncLiveSections() {
        guard let session, isActive else { return }
        let epoch = sessionEpoch
        let sections = currentSections(epoch: epoch)
        let changed = sections.filter { sessionSections[$0.key] != $0.value }
        guard !changed.isEmpty else { return }
        Task { [weak self] in
            try? await session.updateSections(changed)
            guard let self, self.sessionEpoch == epoch, self.session === session else { return }
            for (k, v) in changed { self.sessionSections[k] = v }
        }
    }

    private func recentWorkerHistory() -> [PiChatMessage] {
        var history = conversation.orderedMessages.filter { !$0.isError }
        // Keep history ending on an assistant turn so the worker's prompt doesn't duplicate the trailing user message.
        while let last = history.last, last.isUser { history.removeLast() }
        return history
            .suffix(8)
            .map { message in
                PiChatMessage(
                    role: message.isUser ? .user : .assistant,
                    text: message.isUser ? message.agentText(articleLimit: 4_000) : message.text
                )
            }
    }

    private func currentSections(epoch: Int) -> [String: String] {
        let toolbox = AssistantToolbox(assistant: assistant, context: context)
        let appsToolbox = AppsToolbox(context: context, assistantID: assistant.id) { [weak self] in
            guard let self, self.isActive, self.sessionEpoch == epoch, self.assistant.nativeToolsEnabled else { return nil }
            return self.panel.document
        }
        var sections = toolbox.sections
        if assistant.nativeToolsEnabled { sections["apps"] = appsToolbox.section }
        if app.backgroundProcessing {
            let bgToolbox = BackgroundToolbox(assistant: assistant, conversationID: conversation.id, manager: app.tasks,
                                              app: app, context: context)
            sections["background_tasks"] = bgToolbox.section
        }
        let scheduleToolbox = ScheduleToolbox(assistant: assistant, conversationID: conversation.id, app: app, context: context)
        let voiceToolbox = VoiceToolbox(assistant: assistant, app: app, context: context)
        sections["scheduled_tasks"] = scheduleToolbox.section
        sections["voice"] = voiceToolbox.section
        return sections
    }

    // MARK: Session

    /// `pendingUserMessage`: the request being sent is already saved as the last message and must
    /// not be part of the history (it's sent as the prompt). False when building ahead of time.
    private func ensureSession(pendingUserMessage: Bool) async throws -> PiSession {
        let runtime = runtimeOverride ?? app.pi
        let epoch = sessionEpoch
        if runtimeOverride == nil {
            guard app.auth.isSignedIn else { throw AuthError.notSignedIn }
            try await app.ensurePi()
        } else {
            try await runtime.start()
        }
        try Task.checkCancellation()
        let modelId: String
        if runtimeOverride != nil {
            modelId = assistant.modelId.isEmpty ? "gpt-6.2-sol" : assistant.modelId
        } else {
            modelId = await app.resolvedModelId(for: assistant)
        }
        try Task.checkCancellation()
        // Fresh credentials every turn: refreshed OAuth tokens or edited headers start a new session.
        let servers = await app.mcp.resolvedConfigs(for: enabledServers())
        try Task.checkCancellation()
        let serverSignature = servers.map { "\($0.id)=\($0.url)#\($0.headers.sorted { $0.key < $1.key }.map { "\($0.key):\($0.value)" }.joined(separator: ";").hashValue)" }
        let toolbox = AssistantToolbox(assistant: assistant, context: context)
        let appsToolbox = AppsToolbox(context: context, assistantID: assistant.id) { [weak self] in
            guard let self, self.isActive, self.sessionEpoch == epoch, self.assistant.nativeToolsEnabled else { return nil }
            return self.panel.document
        }
        let bgToolbox = BackgroundToolbox(
            assistant: assistant,
            conversationID: conversation.id,
            manager: app.tasks,
            app: app,
            context: context,
            originatedByVoice: { [weak self] in self?.lastTurnByVoice ?? false },
            recentHistory: { [weak self] in self?.recentWorkerHistory() ?? [] },
            openAppContext: { [weak self] in self?.ambientContext?()?.note }
        )
        let scheduleToolbox = ScheduleToolbox(assistant: assistant, conversationID: conversation.id, app: app, context: context)
        let voiceToolbox = VoiceToolbox(assistant: assistant, app: app, context: context)
        var sections = toolbox.sections
        if assistant.nativeToolsEnabled { sections["apps"] = appsToolbox.section }
        if app.backgroundProcessing { sections["background_tasks"] = bgToolbox.section }
        sections["scheduled_tasks"] = scheduleToolbox.section
        sections["voice"] = voiceToolbox.section
        let signature = [assistant.systemPrompt, modelId, assistant.reasoningEffort, assistant.name,
                         serverSignature.joined(separator: ","), String(assistant.nativeToolsEnabled),
                         String(app.backgroundProcessing), currentVoice()?.language ?? ""].joined(separator: "|")
        guard epoch == sessionEpoch else { throw CancellationError() }
        if let session, signature == sessionSignature {
            // Memory, skills, apps, background tasks, schedules or voice changed: update prompt sections in place —
            // the transcript, tool results and prompt cache all survive.
            let changed = sections.filter { sessionSections[$0.key] != $0.value }
            if !changed.isEmpty {
                try await session.updateSections(changed)
                guard !Task.isCancelled, epoch == sessionEpoch else { throw CancellationError() }
                sessionSections = sections
            }
            return session
        }
        session?.close()
        // History excludes the message we're about to send (it's the last user message).
        var history = conversation.orderedMessages.filter { !$0.isError }
        if pendingUserMessage, let last = history.last, last.isUser { history.removeLast() }
        let recent = Array(history.suffix(40))
        let bgGuide = app.backgroundProcessing ? BackgroundToolbox.guide : ""
        let bgTools = app.backgroundProcessing ? bgToolbox.tools() : []
        let voiceGuide = app.backgroundProcessing ? VoiceToolbox.foregroundGuide : VoiceToolbox.workerGuide
        let voiceTools = voiceToolbox.foregroundTools(includeDirectClone: !app.backgroundProcessing)
        let config = PiSessionConfig(
            id: conversation.id.uuidString + "-" + UUID().uuidString.prefix(8),
            systemPrompt: systemPrompt() + AssistantToolbox.guide + (assistant.nativeToolsEnabled ? AppsToolbox.guide : "")
                + bgGuide + voiceGuide + ScheduleToolbox.guide + Self.earlierToolResults(recent),
            modelId: modelId,
            reasoning: assistant.reasoningEffort == "off" ? nil : assistant.reasoningEffort,
            history: recent.map { message in
                PiChatMessage(role: message.isUser ? .user : .assistant,
                              text: message.isUser ? message.agentText(articleLimit: 8_000)
                                  : message.wasInterrupted ? message.text + " [interrupted by the user]" : message.text)
            },
            mcpServers: servers,
            nativeTools: app.nativeTools(for: assistant) + toolbox.tools()
                + (assistant.nativeToolsEnabled ? appsToolbox.tools() : [])
                + bgTools + voiceTools + scheduleToolbox.tools(),
            sections: sections
        )
        let newSession = try await runtime.makeSession(config)
        guard epoch == sessionEpoch, !Task.isCancelled else {
            // The conversation changed while this was being built.
            newSession.close()
            throw CancellationError()
        }
        if !newSession.warnings.isEmpty {
            errorMessage = newSession.warnings.joined(separator: "\n")
        }
        session = newSession
        sessionSignature = signature
        sessionSections = sections
        return newSession
    }

    /// Tool results from earlier replies, so "tell me more about the second one" still works
    /// after the app restarts (a live session already has the full results).
    static func earlierToolResults(_ history: [ChatMessage]) -> String {
        var blocks: [String] = []
        var budget = 6_000
        var lastUserText = ""
        for message in history {
            if message.isUser { lastUserText = message.text; continue }
            guard !message.toolContext.isEmpty, budget > 0 else { continue }
            let block = "For your reply to “\(lastUserText.prefix(120))”:\n\(message.toolContext.prefix(budget))"
            budget -= block.count
            blocks.append(block)
        }
        guard !blocks.isEmpty else { return "" }
        return "\n\n# Tool results from earlier in this conversation\nUse these to answer follow-up questions; call the tools again if you need fresher or fuller data.\n\n"
            + blocks.suffix(6).joined(separator: "\n\n")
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

    private func decodedVoice(for profile: VoiceProfile?) -> ReverbVoice? {
        guard let profile else { cachedVoice = nil; return nil }
        if let cached = cachedVoice, cached.id == profile.id, cached.dataCount == profile.voiceData.count,
           cached.language == profile.language {
            return cached.voice
        }
        let decoded = profile.reverbVoice
        cachedVoice = (profile.id, profile.voiceData.count, profile.language, decoded)
        return decoded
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
        - Reply conversationally and concisely — usually one to four sentences — unless the user asks for depth. \
        Write numbers, units and abbreviations the way they should be spoken; no emoji or raw URLs in sentences.
        - Your reply is also shown on screen, so use markdown when it genuinely helps the reader: a short list, \
        **bold** for key facts, a table for comparisons, a code block for code. Tables, code blocks and images \
        are shown but not read aloud, so the sentences around them must make sense on their own.
        - To show a picture, put ![short description](image URL) on its own line, using a direct image URL from \
        image_search or web_fetch results. Never invent image URLs.
        - For richer output — charts, formatted reports, itineraries, printable or interactive pages — call \
        create_html_file, then say in a sentence what you made. Don't paste HTML into your reply.
        - When you look something up, summarize what you found in plain speech and name the source.
        - If you need a detail from the user, ask one short question.

        Current date and time: \(now) (\(TimeZone.current.identifier)). User locale: \(Locale.current.identifier).
        """
    }

    // MARK: Helpers

    static var microphoneGranted: Bool { AVAudioApplicationBridge.isGranted }

    static func requestMicrophone() async -> Bool {
        await withCheckedContinuation { cont in
            AVAudioApplicationBridge.requestRecordPermission { cont.resume(returning: $0) }
        }
    }

    private static func title(from text: String) -> String {
        let words = text.split(separator: " ").prefix(7).joined(separator: " ")
        return words.count < text.count ? words + "…" : words
    }

    static func friendlyError(_ message: String) -> String {
        if message.contains("401") || message.localizedCaseInsensitiveContains("unauthorized") {
            return "ChatGPT rejected the request. Try signing out and back in from Settings."
        }
        if message.contains("429") || message.localizedCaseInsensitiveContains("usage limit") {
            return "You've hit your ChatGPT plan's usage limit. Try again later or pick a smaller model."
        }
        return message
    }
}
