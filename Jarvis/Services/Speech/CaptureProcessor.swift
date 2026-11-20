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
    }

    static let targetSampleRate: Double = 16_000

    var onEvent: (@Sendable (Event) -> Void)?

    private let lock = NSLock()
    private var converter: AVAudioConverter?
    private let outputFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!

    private var recording = false
    private var samples: [Float] = []
    private var silenceTimeout: TimeInterval?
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
        set { lock.withLock { _bargeInEnabled = newValue; bargeInTime = 0 } }
    }

    var currentLevel: Float { lock.withLock { level } }

    func prepare(inputFormat: AVAudioFormat) {
        lock.withLock { converter = AVAudioConverter(from: inputFormat, to: outputFormat) }
    }

    func begin(silenceTimeout: TimeInterval?) {
        lock.withLock {
            recording = true
            samples.removeAll(keepingCapacity: true)
            self.silenceTimeout = silenceTimeout
            speechDetected = false
            speechTime = 0
            silenceTime = 0
            endSignalled = false
        }
    }

    func end() -> [Float] {
        lock.withLock {
            recording = false
            let out = samples
            samples.removeAll()
            return out
        }
    }

    func process(_ buffer: AVAudioPCMBuffer) {
        guard buffer.frameLength > 0 else { return }
        let duration = Double(buffer.frameLength) / buffer.format.sampleRate
        let db = Self.rmsDB(buffer)

        var events: [Event] = []
        lock.lock()
        level = max(0, min(1, (db + 55) / 45))

        if recording {
            if let converted = convert(buffer) { samples.append(contentsOf: converted) }
            let threshold = max(noiseFloorDB + 9, -48)
            if db > threshold {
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
                    if bargeInTime >= 0.3 {
                        bargeInTime = 0
                        _bargeInEnabled = false
                        events.append(.bargeIn)
                    }
                } else {
                    bargeInTime = max(0, bargeInTime - duration)
                }
            }
        }
        lock.unlock()
        events.forEach { onEvent?($0) }
    }

    /// Must be called with the lock held.
    private func convert(_ buffer: AVAudioPCMBuffer) -> [Float]? {
        guard let converter else { return nil }
        let ratio = outputFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio + 32)
        guard let out = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else { return nil }
        let provided = OnceFlag()
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            if provided.fire() {
                status.pointee = .haveData
                return buffer
            }
            status.pointee = .noDataNow
            return nil
        }
        guard error == nil, let data = out.floatChannelData?[0] else { return nil }
        return Array(UnsafeBufferPointer(start: data, count: Int(out.frameLength)))
    }

    private static func rmsDB(_ buffer: AVAudioPCMBuffer) -> Float {
        guard let data = buffer.floatChannelData else { return -100 }
        let n = Int(buffer.frameLength)
        let channels = Int(buffer.format.channelCount)
        var sum: Float = 0
        for c in 0..<channels {
            let ch = data[c]
            for i in 0..<n { sum += ch[i] * ch[i] }
        }
        let rms = sqrt(sum / Float(max(1, n * channels)))
        return 20 * log10(max(rms, 1e-7))
    }
}
