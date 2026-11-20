@preconcurrency import AVFoundation
import Foundation

enum AudioUtils {
    /// High-quality sample-rate conversion of mono float audio.
    static func resample(_ samples: [Float], from source: Double, to target: Double) -> [Float] {
        guard source != target, !samples.isEmpty,
              let inFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: source, channels: 1, interleaved: false),
              let outFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: target, channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: inFormat, to: outFormat),
              let input = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: AVAudioFrameCount(samples.count))
        else { return samples }
        converter.sampleRateConverterQuality = AVAudioQuality.max.rawValue
        input.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { input.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
        let capacity = AVAudioFrameCount(Double(samples.count) * target / source + 1024)
        guard let output = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: capacity) else { return samples }
        let once = OnceFlag()
        var error: NSError?
        converter.convert(to: output, error: &error) { _, status in
            if once.fire() { status.pointee = .haveData; return input }
            status.pointee = .endOfStream
            return nil
        }
        guard error == nil, let data = output.floatChannelData?[0] else { return samples }
        return Array(UnsafeBufferPointer(start: data, count: Int(output.frameLength)))
    }

    /// Converts any PCM buffer to mono float at `targetRate`.
    static func monoSamples(from buffer: AVAudioPCMBuffer, targetRate: Double) -> [Float] {
        let format = buffer.format
        let frames = Int(buffer.frameLength)
        guard frames > 0 else { return [] }
        var mono = [Float](repeating: 0, count: frames)
        let channels = Int(format.channelCount)
        if let data = buffer.floatChannelData {
            for c in 0..<channels { for i in 0..<frames { mono[i] += data[c][i] } }
        } else if let data = buffer.int16ChannelData {
            for c in 0..<channels { for i in 0..<frames { mono[i] += Float(data[c][i]) / 32768 } }
        } else if let data = buffer.int32ChannelData {
            for c in 0..<channels { for i in 0..<frames { mono[i] += Float(data[c][i]) / 2_147_483_648 } }
        }
        if channels > 1 { let scale = 1 / Float(channels); for i in 0..<frames { mono[i] *= scale } }
        return resample(mono, from: format.sampleRate, to: targetRate)
    }

    static func writeWAV(_ samples: [Float], sampleRate: Double, to url: URL) throws {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false)!
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: sampleRate, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
        ]
        let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)) else { return }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
        try file.write(from: buffer)
    }

    /// Downsampled absolute-peak envelope for drawing waveforms.
    static func envelope(_ samples: [Float], buckets: Int) -> [Float] {
        guard !samples.isEmpty, buckets > 0 else { return [] }
        let size = max(1, samples.count / buckets)
        var out: [Float] = []
        out.reserveCapacity(buckets)
        var i = 0
        while i < samples.count && out.count < buckets {
            let end = min(samples.count, i + size)
            var peak: Float = 0
            for j in i..<end { peak = max(peak, abs(samples[j])) }
            out.append(peak)
            i = end
        }
        let maxPeak = out.max() ?? 1
        return maxPeak > 0 ? out.map { $0 / maxPeak } : out
    }
}
