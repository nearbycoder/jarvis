import Accelerate
@preconcurrency import AVFoundation
import Foundation

/// Runs on the realtime audio thread: converts microphone audio to 16 kHz mono for Whisper,
/// meters it, and runs an adaptive energy VAD for end-of-speech and barge-in detection.
final class CaptureProcessor: @unchecked Sendable {
    enum Event: Sendable {
        case speechStarted
        case endOfSpeech
        case bargeIn
        case maxDurationReached
        /// Nobody started talking within the no-speech timeout (e.g. a follow-up window closed).
        case noSpeech
    }

    static let targetSampleRate: Double = 16_000

    var onEvent: (@Sendable (Event, UInt64) -> Void)?

    private let lock = NSLock()
    private var converter: AVAudioConverter?
    private var convertBuffer: AVAudioPCMBuffer?
    private let outputFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!

    private var generation: UInt64 = 0
    private var recording = false
    private var samples: [Float] = []
    private var silenceTimeout: TimeInterval?
    private var noSpeechTimeout: TimeInterval?
    private var elapsed: TimeInterval = 0
    private var voiced: TimeInterval = 0
    private let maxDuration: TimeInterval = 90
    private let minSpeech: TimeInterval = 0.25

    private var noiseFloorDB: Float = -55
    private var speechDetected = false
    private var speechTime: TimeInterval = 0
    private var silenceTime: TimeInterval = 0
    private var endSignalled = false
    private var level: Float = 0

    private var _bargeInEnabled = false
    private var bargeInTime: TimeInterval = 0

    var bargeInEnabled: Bool {
        get { lock.withLock { _bargeInEnabled } }
        set {
            lock.withLock {
                if !recording { generation &+= 1 }
                _bargeInEnabled = newValue
                bargeInTime = 0
            }
        }
    }

    func isCurrent(generation: UInt64) -> Bool { lock.withLock { self.generation == generation } }

    var currentLevel: Float { lock.withLock { level } }

    func prepare(inputFormat: AVAudioFormat) {
        lock.withLock { converter = AVAudioConverter(from: inputFormat, to: outputFormat) }
    }

    func begin(silenceTimeout: TimeInterval?, noSpeechTimeout: TimeInterval? = nil) {
        lock.withLock {
            generation &+= 1
            recording = true
            samples.removeAll(keepingCapacity: true)
            if samples.capacity < 80_000 { samples.reserveCapacity(80_000) }
            converter?.reset()
            self.silenceTimeout = silenceTimeout
            self.noSpeechTimeout = noSpeechTimeout
            elapsed = 0
            voiced = 0
            speechDetected = false
            speechTime = 0
            silenceTime = 0
            endSignalled = false
        }
    }

    func end() -> [Float] {
        lock.withLock {
            generation &+= 1
            recording = false
            let out = samples
            samples.removeAll()
            return out
        }
    }

    /// Seconds of voiced audio (above the adaptive threshold) in the current/last capture.
    var voicedSeconds: TimeInterval { lock.withLock { voiced } }

    /// Whether real speech has been detected during the current capture window.
    var hasDetectedSpeech: Bool { lock.withLock { speechDetected } }

    func process(_ buffer: AVAudioPCMBuffer) {
        guard buffer.frameLength > 0 else { return }
        let duration = Double(buffer.frameLength) / buffer.format.sampleRate
        let db = Self.rmsDB(buffer)

        var events: [Event] = []
        lock.lock()
        level = max(0, min(1, (db + 55) / 45))

        if recording {
            appendConverted(buffer)
            elapsed += duration
            let threshold = max(noiseFloorDB + 9, -48)
            if db > threshold {
                voiced += duration
                speechTime += duration
                silenceTime = 0
                if !speechDetected && speechTime >= minSpeech {
                    speechDetected = true
                    events.append(.speechStarted)
                }
            } else {
                if !speechDetected { noiseFloorDB = noiseFloorDB * 0.95 + max(db, -80) * 0.05 }
                if speechDetected { silenceTime += duration }
            }
            if let timeout = silenceTimeout, speechDetected, !endSignalled, silenceTime >= timeout {
                endSignalled = true
                events.append(.endOfSpeech)
            }
            if let wait = noSpeechTimeout, !speechDetected, !endSignalled, elapsed >= wait {
                endSignalled = true
                events.append(.noSpeech)
            }
            if !endSignalled, Double(samples.count) / Self.targetSampleRate >= maxDuration {
                endSignalled = true
                events.append(.maxDurationReached)
            }
        } else {
            if db < noiseFloorDB + 6 { noiseFloorDB = noiseFloorDB * 0.98 + max(db, -80) * 0.02 }
            if _bargeInEnabled {
                // Higher threshold while the assistant talks: residual echo must not trigger it.
                if db > max(noiseFloorDB + 18, -36) {
                    bargeInTime += duration
                    // Sustained, loud speech only — a cough, tap or the TV's peaks won't do it.
                    if bargeInTime >= 0.45 {
                        bargeInTime = 0
                        _bargeInEnabled = false
                        events.append(.bargeIn)
                    }
                } else {
                    bargeInTime = max(0, bargeInTime - duration)
                }
            }
        }
        let eventGeneration = generation
        lock.unlock()
        events.forEach { onEvent?($0, eventGeneration) }
    }

    /// Converts `buffer` into `samples` using a reused scratch buffer. Must be called with the lock held.
    private func appendConverted(_ buffer: AVAudioPCMBuffer) {
        guard let converter else { return }
        let ratio = outputFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio + 32)
        let out: AVAudioPCMBuffer
        if let existing = convertBuffer, existing.frameCapacity >= capacity {
            existing.frameLength = 0
            out = existing
        } else if let fresh = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) {
            convertBuffer = fresh
            out = fresh
        } else {
            return
        }
        nonisolated(unsafe) var provided = false
        nonisolated(unsafe) let source = buffer
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            if !provided {
                provided = true
                status.pointee = .haveData
                return source
            }
            status.pointee = .noDataNow
            return nil
        }
        guard error == nil, out.frameLength > 0, let data = out.floatChannelData?[0] else { return }
        samples.append(contentsOf: UnsafeBufferPointer(start: data, count: Int(out.frameLength)))
    }

    private static func rmsDB(_ buffer: AVAudioPCMBuffer) -> Float {
        guard let data = buffer.floatChannelData else { return -100 }
        let n = Int(buffer.frameLength)
        let channels = Int(buffer.format.channelCount)
        guard n > 0, channels > 0 else { return -100 }
        var totalEnergy: Float = 0
        for c in 0..<channels {
            var channelEnergy: Float = 0
            vDSP_svesq(data[c], 1, &channelEnergy, vDSP_Length(n))
            totalEnergy += channelEnergy
        }
        let rms = sqrt(totalEnergy / Float(n * channels))
        return 20 * log10(max(rms, 1e-7))
    }
}
