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
    @ObservationIgnored private var graphReady = false
    @ObservationIgnored private var tapInstalled = false
    @ObservationIgnored private var pendingBuffers = 0
    @ObservationIgnored private var playbackGeneration = 0
    @ObservationIgnored private var drainWaiters: [CheckedContinuation<Void, Never>] = []
    @ObservationIgnored private let outputMeter = LevelMeter()

    /// Called on the main actor for capture events (speech start / end of speech / barge-in).
    @ObservationIgnored var onCaptureEvent: ((CaptureProcessor.Event) -> Void)?

    private init() {
        capture.onEvent = { [weak self] event in
            Task { @MainActor in self?.handle(event) }
        }
        NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            let typeValue = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            MainActor.assumeIsolated {
                if typeValue == AVAudioSession.InterruptionType.ended.rawValue {
                    try? self?.ensureRunning()
                }
            }
        }
        NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.graphReady = false
                self.tapInstalled = false
                try? self.ensureRunning()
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

    func ensureRunning() throws {
        if !graphReady {
            try configureSession()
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
        startMeterLoopIfNeeded()
    }

    /// Built outside the main actor so the realtime audio thread never asserts main-actor isolation.
    nonisolated private static func makeCaptureTap(_ processor: CaptureProcessor) -> AVAudioNodeTapBlock {
        { buffer, _ in processor.process(buffer) }
    }

    nonisolated private static func makeMeterTap(_ meter: LevelMeter) -> AVAudioNodeTapBlock {
        { buffer, _ in meter.ingest(buffer) }
    }

    // MARK: Capture

    func beginCapture(silenceTimeout: TimeInterval?) throws {
        try ensureRunning()
        capture.begin(silenceTimeout: silenceTimeout)
        isCapturing = true
    }

    /// Stops recording and returns 16 kHz mono samples.
    func endCapture() -> [Float] {
        isCapturing = false
        return capture.end()
    }

    func cancelCapture() {
        isCapturing = false
        _ = capture.end()
    }

    /// Listen for the user starting to talk over the assistant (barge-in).
    func setBargeInMonitoring(_ enabled: Bool) {
        capture.bargeInEnabled = enabled
    }

    private func handle(_ event: CaptureProcessor.Event) {
        onCaptureEvent?(event)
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
        let generation = playbackGeneration
        player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            Task { @MainActor in self?.bufferFinished(generation: generation) }
        }
        if !player.isPlaying { player.play() }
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

    func stopPlayback() {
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
                let input = self.capture.currentLevel
                let output = self.isPlaying ? self.outputMeter.level : 0
                self.inputLevel = self.inputLevel * 0.6 + input * 0.4
                self.outputLevel = self.outputLevel * 0.6 + output * 0.4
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
        let n = Int(buffer.frameLength)
        var sum: Float = 0
        for i in 0..<n { sum += data[i] * data[i] }
        let rms = sqrt(sum / Float(n))
        let db = 20 * log10(max(rms, 1e-7))
        let normalized = max(0, min(1, (db + 55) / 50))
        lock.withLock { value = normalized }
    }
}
