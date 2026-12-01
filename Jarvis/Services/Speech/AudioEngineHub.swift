import Accelerate
@preconcurrency import AVFoundation
import Foundation
import Observation

/// One AVAudioEngine for both microphone capture and assistant playback, so the system's
/// voice-processing I/O can cancel the assistant's own voice (echo) and allow barge-in.
@MainActor
@Observable
final class AudioEngineHub {
    static let shared = AudioEngineHub()

    /// 0…1 microphone level (smoothed) for the UI.
    private(set) var inputLevel: Float = 0
    /// 0…1 playback level for the UI.
    private(set) var outputLevel: Float = 0
    private(set) var isPlaying = false
    private(set) var isCapturing = false

    @ObservationIgnored let capture = CaptureProcessor()
    @ObservationIgnored private let engine = AVAudioEngine()
    @ObservationIgnored private let player = AVAudioPlayerNode()
    @ObservationIgnored let playbackFormat = AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1)!
    @ObservationIgnored private var ownsAudioSession = false
    @ObservationIgnored private var graphReady = false
    @ObservationIgnored private var tapInstalled = false
    @ObservationIgnored private var pendingBuffers = 0
    @ObservationIgnored private(set) var playbackGeneration = 0
    @ObservationIgnored private var drainWaiters: [CheckedContinuation<Void, Never>] = []
    @ObservationIgnored private let outputMeter = LevelMeter()

    /// Called on the main actor for capture events (speech start / end of speech / barge-in).
    @ObservationIgnored var onCaptureEvent: ((CaptureProcessor.Event) -> Void)?

    private init() {
        capture.onEvent = { [weak self] event, generation in
            Task { @MainActor in
                guard let self, self.capture.isCurrent(generation: generation) else { return }
                self.onCaptureEvent?(event)
            }
        }
        NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            let typeValue = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            MainActor.assumeIsolated {
                if self?.ownsAudioSession == true, typeValue == AVAudioSession.InterruptionType.ended.rawValue {
                    try? self?.ensureRunning()
                }
            }
        }
        NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.graphReady = false
                self.tapInstalled = false
                if self.ownsAudioSession { try? self.ensureRunning() }
            }
        }
    }

    // MARK: Session / graph

    func configureSession() throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .voiceChat,
                                options: [.defaultToSpeaker, .allowBluetoothHFP, .allowBluetoothA2DP, .duckOthers])
        try session.setPreferredSampleRate(48_000)
        try session.setPreferredIOBufferDuration(0.02)
        try session.setActive(true, options: [])
    }

    /// Return the microphone and output route when the user stops or switches assistants.
    func releaseSession() {
        guard ownsAudioSession else { return }
        ownsAudioSession = false
        engine.stop()
        graphReady = false
        tapInstalled = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    func ensureRunning() throws {
        if !graphReady {
            try configureSession()
            ownsAudioSession = true
            #if !targetEnvironment(simulator)
            // Echo cancellation + noise suppression for full-duplex conversation.
            try? engine.inputNode.setVoiceProcessingEnabled(true)
            #endif
            if player.engine == nil { engine.attach(player) }
            engine.connect(player, to: engine.mainMixerNode, format: playbackFormat)
            player.removeTap(onBus: 0)
            player.installTap(onBus: 0, bufferSize: 1024, format: playbackFormat,
                              block: Self.makeMeterTap(outputMeter))
            graphReady = true
            applyInputMute()
        }
        if !tapInstalled {
            let input = engine.inputNode
            let format = input.outputFormat(forBus: 0)
            input.removeTap(onBus: 0)
            if format.sampleRate > 0, format.channelCount > 0 {
                capture.prepare(inputFormat: format)
                input.installTap(onBus: 0, bufferSize: 1024, format: format, block: Self.makeCaptureTap(capture))
                tapInstalled = true
            }
        }
        if !engine.isRunning {
            engine.prepare()
            try engine.start()
        }
        if isCapturing || isPlaying { startMeterLoopIfNeeded() }
    }

    /// Built outside the main actor so the realtime audio thread never asserts main-actor isolation.
    nonisolated private static func makeCaptureTap(_ processor: CaptureProcessor) -> AVAudioNodeTapBlock {
        { buffer, _ in processor.process(buffer) }
    }

    nonisolated private static func makeMeterTap(_ meter: LevelMeter) -> AVAudioNodeTapBlock {
        { buffer, _ in meter.ingest(buffer) }
    }

    // MARK: Capture

    func beginCapture(silenceTimeout: TimeInterval?, noSpeechTimeout: TimeInterval? = nil) throws {
        try ensureRunning()
        // Capturing always means the user asked to talk; never record a muted (silent) input.
        if inputMuted { setInputMuted(false) }
        capture.begin(silenceTimeout: silenceTimeout, noSpeechTimeout: noSpeechTimeout)
        isCapturing = true
        startMeterLoopIfNeeded()
    }

    /// Voiced seconds detected in the current/last capture.
    var capturedVoicedSeconds: TimeInterval { capture.voicedSeconds }

    /// Whether the user has started speaking in the current capture window.
    var hasDetectedSpeech: Bool { capture.hasDetectedSpeech }

    /// Stops recording and returns 16 kHz mono samples.
    func endCapture() -> [Float] {
        isCapturing = false
        return capture.end()
    }

    func cancelCapture() {
        isCapturing = false
        _ = capture.end()
    }

    @ObservationIgnored private var inputMuted = false

    /// Hard-mutes the microphone (voice-processing input) so nothing is picked up while muted.
    /// Playback is unaffected.
    func setInputMuted(_ muted: Bool) {
        inputMuted = muted
        if muted { capture.bargeInEnabled = false }
        applyInputMute()
    }

    private func applyInputMute() {
        #if !targetEnvironment(simulator)
        let input = engine.inputNode
        if input.isVoiceProcessingEnabled { input.isVoiceProcessingInputMuted = inputMuted }
        #endif
    }

    /// Listen for the user starting to talk over the assistant (barge-in).
    func setBargeInMonitoring(_ enabled: Bool) {
        capture.bargeInEnabled = enabled
    }

    // MARK: Playback

    /// Schedules 24 kHz mono samples; returns immediately.
    func enqueue(_ samples: [Float]) {
        guard !samples.isEmpty, let buffer = AVAudioPCMBuffer(pcmFormat: playbackFormat, frameCapacity: AVAudioFrameCount(samples.count)) else { return }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { src in
            buffer.floatChannelData![0].update(from: src.baseAddress!, count: samples.count)
        }
        do { try ensureRunning() } catch { return }
        pendingBuffers += 1
        isPlaying = true
        startMeterLoopIfNeeded()
        let generation = playbackGeneration
        player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            Task { @MainActor in self?.bufferFinished(generation: generation) }
        }
        if !player.isPlaying && !isPlaybackPaused { player.play() }
    }

    private func bufferFinished(generation: Int) {
        guard generation == playbackGeneration else { return }
        pendingBuffers = max(0, pendingBuffers - 1)
        if pendingBuffers == 0 {
            isPlaying = false
            let waiters = drainWaiters
            drainWaiters.removeAll()
            waiters.forEach { $0.resume() }
        }
    }

    /// Suspends until everything scheduled so far has been played (or playback was stopped).
    func waitForPlaybackToDrain() async {
        if pendingBuffers == 0 { return }
        await withCheckedContinuation { drainWaiters.append($0) }
    }

    /// Holds playback (scheduled audio is kept) — used while checking whether a barge-in is real.
    private(set) var isPlaybackPaused = false

    /// Also holds audio scheduled while paused, so a reply that starts mid-check stays quiet.
    func pausePlayback() {
        guard !isPlaybackPaused else { return }
        if pendingBuffers > 0 { player.pause() }
        isPlaybackPaused = true
    }

    func resumePlayback() {
        guard isPlaybackPaused else { return }
        isPlaybackPaused = false
        if pendingBuffers > 0 { player.play() }
    }

    func stopPlayback() {
        isPlaybackPaused = false
        playbackGeneration += 1
        player.stop()
        pendingBuffers = 0
        isPlaying = false
        let waiters = drainWaiters
        drainWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    // MARK: Metering

    @ObservationIgnored private var meterTask: Task<Void, Never>?

    private func startMeterLoopIfNeeded() {
        guard meterTask == nil else { return }
        meterTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(33))
                guard let self else { return }
                let activeInput = self.isCapturing ? self.capture.currentLevel : 0
                let activeOutput = (self.isPlaying && !self.isPlaybackPaused) ? self.outputMeter.level : 0
                var nextInput = self.inputLevel * 0.6 + activeInput * 0.4
                var nextOutput = self.outputLevel * 0.6 + activeOutput * 0.4
                if nextInput < 0.005, activeInput == 0 { nextInput = 0 }
                if nextOutput < 0.005, activeOutput == 0 { nextOutput = 0 }
                if abs(nextInput - self.inputLevel) > 0.002 || (nextInput == 0 && self.inputLevel != 0) {
                    self.inputLevel = nextInput
                }
                if abs(nextOutput - self.outputLevel) > 0.002 || (nextOutput == 0 && self.outputLevel != 0) {
                    self.outputLevel = nextOutput
                }
                if !self.isCapturing && !self.isPlaying && self.inputLevel == 0 && self.outputLevel == 0 {
                    self.meterTask = nil
                    return
                }
            }
        }
    }
}

/// Lock-protected RMS meter fed from an audio tap.
final class LevelMeter: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Float = 0

    var level: Float { lock.withLock { value } }

    func ingest(_ buffer: AVAudioPCMBuffer) {
        guard let data = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return }
        var rms: Float = 0
        vDSP_rmsqv(data, 1, &rms, vDSP_Length(buffer.frameLength))
        let db = 20 * log10(max(rms, 1e-7))
        let normalized = max(0, min(1, (db + 55) / 50))
        lock.withLock { value = normalized }
    }
}
