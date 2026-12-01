import AVFoundation
import Accelerate
import Foundation

/// Audio helpers: loading references, resampling, level/silence processing, WAV output.
public enum ReverbAudio {
    /// Decodes any file AVFoundation reads (wav, aiff, caf, m4a, mp3, …) to mono float32 at its native rate.
    public static func loadMono(url: URL) throws -> (samples: [Float], sampleRate: Double) {
        let file = try AVAudioFile(forReading: url)
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: file.processingFormat.sampleRate,
                                   channels: file.processingFormat.channelCount, interleaved: false)!
        let capacity = AVAudioFrameCount(file.length)
        guard capacity > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else {
            return ([], format.sampleRate)
        }
        try file.read(into: buffer)
        return (downmix(buffer), format.sampleRate)
    }

    /// Averages a PCM buffer's channels into one.
    public static func downmix(_ buffer: AVAudioPCMBuffer) -> [Float] {
        let frames = Int(buffer.frameLength)
        let channels = Int(buffer.format.channelCount)
        guard frames > 0, let data = buffer.floatChannelData else { return [] }
        if channels == 1 { return Array(UnsafeBufferPointer(start: data[0], count: frames)) }
        var mono = [Float](repeating: 0, count: frames)
        for c in 0..<channels { vDSP_vadd(mono, 1, data[c], 1, &mono, 1, vDSP_Length(frames)) }
        var scale = 1 / Float(channels)
        vDSP_vsmul(mono, 1, &scale, &mono, 1, vDSP_Length(frames))
        return mono
    }

    /// High-quality sample-rate conversion (AVAudioConverter, mastering-grade polyphase sinc).
    public static func resample(_ samples: [Float], from sourceRate: Double, to targetRate: Double) throws -> [Float] {
        guard sourceRate != targetRate, !samples.isEmpty else { return samples }
        guard let inFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sourceRate, channels: 1, interleaved: false),
              let outFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: targetRate, channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: inFormat, to: outFormat),
              let input = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: AVAudioFrameCount(samples.count))
        else { throw ReverbError.runtime("Cannot create a resampler from \(sourceRate) Hz to \(targetRate) Hz.") }
        converter.sampleRateConverterQuality = AVAudioQuality.max.rawValue
        converter.sampleRateConverterAlgorithm = AVSampleRateConverterAlgorithm_Mastering
        input.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { src in
            input.floatChannelData![0].update(from: src.baseAddress!, count: samples.count)
        }
        let expected = Int((Double(samples.count) * targetRate / sourceRate).rounded(.up)) + 1024
        guard let output = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: AVAudioFrameCount(expected)) else {
            throw ReverbError.runtime("Cannot allocate the resampled buffer.")
        }
        nonisolated(unsafe) var supplied = false
        nonisolated(unsafe) let source = input
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, outStatus in
            if supplied {
                outStatus.pointee = .endOfStream
                return nil
            }
            supplied = true
            outStatus.pointee = .haveData
            return source
        }
        if status == .error { throw ReverbError.runtime("Resampling failed: \(error?.localizedDescription ?? "unknown")") }
        return Array(UnsafeBufferPointer(start: output.floatChannelData![0], count: Int(output.frameLength)))
    }

    /// Mono 24 kHz samples of a file, ready for the codec encoder.
    public static func loadReference(url: URL) throws -> [Float] {
        let (samples, rate) = try loadMono(url: url)
        return try resample(samples, from: rate, to: Reverb.sampleRate)
    }

    // MARK: - Levels

    static let silenceDB: Float = -50
    static let quietDB: Float = -40
    static let levelDB: Float = -20
    static let peak: Float = 0.99

    static func rms(_ samples: ArraySlice<Float>) -> Float {
        guard !samples.isEmpty else { return 0 }
        var value: Float = 0
        samples.withUnsafeBufferPointer { vDSP_rmsqv($0.baseAddress!, 1, &value, vDSP_Length(samples.count)) }
        return value
    }

    /// Raises a reference quieter than -40 dBFS RMS to -20 dBFS, its peak capped at 0.99.
    public static func raiseQuiet(_ samples: [Float]) -> [Float] {
        let level = rms(samples[...])
        guard level > 0, 20 * log10(level) < quietDB else { return samples }
        var maxMagnitude: Float = 0
        vDSP_maxmgv(samples, 1, &maxMagnitude, vDSP_Length(samples.count))
        var gain = min(pow(10, levelDB / 20) / level, peak / max(maxMagnitude, 1e-9))
        var out = [Float](repeating: 0, count: samples.count)
        vDSP_vsmul(samples, 1, &gain, &out, 1, vDSP_Length(samples.count))
        return out
    }

    /// Per-10 ms-window energies (sum of squares).
    private static func windowEnergies(_ audio: ArraySlice<Float>, window: Int) -> [Double] {
        let windows = audio.count / window
        var energies = [Double](repeating: 0, count: windows)
        audio.withUnsafeBufferPointer { buffer in
            for w in 0..<windows {
                var sum: Float = 0
                vDSP_svesq(buffer.baseAddress! + w * window, 1, &sum, vDSP_Length(window))
                energies[w] = Double(sum)
            }
        }
        return energies
    }

    /// Trims silent edges in 10 ms windows, dropping an isolated edge sound of at most 120 ms
    /// (a codec burst), keeping `keep` seconds of silence at each side.
    public static func trimSilence(_ audio: [Float], sampleRate: Double = Reverb.sampleRate, threshold: Float = -50, keep: Double = 0.1) -> [Float] {
        trimSilence(audio[...], sampleRate: sampleRate, threshold: threshold, keep: keep)
    }

    static func trimSilence(_ audio: ArraySlice<Float>, sampleRate: Double = Reverb.sampleRate, threshold: Float = -50, keep: Double = 0.1) -> [Float] {
        let window = Int(sampleRate) / 100
        let windows = audio.count / window
        guard windows > 0 else { return Array(audio) }
        let energies = windowEnergies(audio, window: window)
        var sounds: [(first: Int, last: Int, loud: Int)] = []
        for w in 0..<windows {
            let level = 20 * log10(sqrt(energies[w] / Double(window)) + 1e-10)
            if level < Double(threshold) { continue }
            if let last = sounds.last, w - last.last <= 20 {
                sounds[sounds.count - 1].last = w
                sounds[sounds.count - 1].loud += 1
            } else {
                sounds.append((w, w, 1))
            }
        }
        guard !sounds.isEmpty else { return Array(audio) }
        if sounds.count > 1, sounds[0].loud <= 12 { sounds.removeFirst() }
        if sounds.count > 1, sounds[sounds.count - 1].loud <= 12 { sounds.removeLast() }
        let margin = ReverbText.roundHalfEven(keep * 100)
        let start = max(sounds[0].first - margin, 0)
        let end = min(sounds[sounds.count - 1].last + 1 + margin, windows)
        let base = audio.startIndex
        return Array(audio[(base + start * window)..<(base + end * window)])
    }

    /// Clamps samples in place to `[-1, 1]` using Accelerate.
    static func clampInPlace(_ audio: inout [Float]) {
        guard !audio.isEmpty else { return }
        var low: Float = -1
        var high: Float = 1
        let count = vDSP_Length(audio.count)
        audio.withUnsafeMutableBufferPointer { buf in
            vDSP_vclip(buf.baseAddress!, 1, &low, &high, buf.baseAddress!, 1, count)
        }
    }

    /// Seconds of a reference that set the speaker's pace: no silent edges (keeping `lead`/`trail`),
    /// inner pauses counted as at most `maxPause` seconds. Levels judged after leveling to RMS 0.1.
    public static func speechLength(_ audio: [Float], sampleRate: Double = Reverb.sampleRate, maxPause: Double = 0.5, lead: Double = 0.1, trail: Double = 0.2) -> Double {
        let window = Int(sampleRate) / 100
        let windows = audio.count / window
        guard windows > 0 else { return Double(audio.count) / sampleRate }
        let energies = windowEnergies(audio[...], window: window)
        let total = energies.reduce(0, +)
        let gain = 0.1 / max(sqrt(total / Double(windows * window)), 1e-8)
        let cap = ReverbText.roundHalfEven(maxPause * 100)
        var first = -1, last = -1, kept = 0
        for w in 0..<windows {
            if 20 * log10(gain * sqrt(energies[w] / Double(window)) + 1e-10) < Double(silenceDB) { continue }
            kept += first < 0 ? 1 : 1 + min(w - last - 1, cap)
            if first < 0 { first = w }
            last = w
        }
        guard first >= 0 else { return Double(audio.count) / sampleRate }
        let edges = min(first, ReverbText.roundHalfEven(lead * 100)) + min(windows - 1 - last, ReverbText.roundHalfEven(trail * 100))
        return Double(kept + edges) / 100
    }

    // MARK: - Output

    /// 16-bit PCM mono WAV bytes.
    public static func wavData(_ samples: [Float], sampleRate: Double = Reverb.sampleRate) -> Data {
        var data = Data()
        func append<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        let bytes = samples.count * 2
        data.append(contentsOf: Array("RIFF".utf8)); append(UInt32(36 + bytes))
        data.append(contentsOf: Array("WAVE".utf8)); data.append(contentsOf: Array("fmt ".utf8))
        append(UInt32(16)); append(UInt16(1)); append(UInt16(1)); append(UInt32(sampleRate)); append(UInt32(sampleRate) * 2)
        append(UInt16(2)); append(UInt16(16))
        data.append(contentsOf: Array("data".utf8)); append(UInt32(bytes))
        let headerBytes = data.count
        data.count += bytes
        data.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
            for (i, sample) in samples.enumerated() {
                let pcm = Int16(max(-1, min(1, sample)) * 32767).littleEndian
                buffer.storeBytes(of: pcm, toByteOffset: headerBytes + i * 2, as: Int16.self)
            }
        }
        return data
    }

    public static func writeWAV(_ samples: [Float], to url: URL, sampleRate: Double = Reverb.sampleRate) throws {
        try wavData(samples, sampleRate: sampleRate).write(to: url)
    }
}
