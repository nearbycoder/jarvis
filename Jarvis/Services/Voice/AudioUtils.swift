import Accelerate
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
        nonisolated(unsafe) var provided = false
        nonisolated(unsafe) let sourceBuffer = input
        var error: NSError?
        converter.convert(to: output, error: &error) { _, status in
            if !provided {
                provided = true
                status.pointee = .haveData
                return sourceBuffer
            }
            status.pointee = .endOfStream
            return nil
        }
        guard error == nil, let data = output.floatChannelData?[0] else { return samples }
        return Array(UnsafeBufferPointer(start: data, count: Int(output.frameLength)))
    }

    /// Converts any PCM buffer to mono float at its native sample rate.
    static func monoSamples(from buffer: AVAudioPCMBuffer) -> [Float] {
        let format = buffer.format
        let frames = Int(buffer.frameLength)
        guard frames > 0 else { return [] }
        let channels = Int(format.channelCount)
        if channels == 1, let data = buffer.floatChannelData {
            return Array(UnsafeBufferPointer(start: data[0], count: frames))
        }
        var mono = [Float](repeating: 0, count: frames)
        if let data = buffer.floatChannelData {
            for c in 0..<channels { vDSP_vadd(mono, 1, data[c], 1, &mono, 1, vDSP_Length(frames)) }
        } else if let data = buffer.int16ChannelData {
            var temp = [Float](repeating: 0, count: frames)
            var scale: Float = 1 / 32768
            for c in 0..<channels {
                vDSP_vflt16(data[c], 1, &temp, 1, vDSP_Length(frames))
                vDSP_vsma(temp, 1, &scale, mono, 1, &mono, 1, vDSP_Length(frames))
            }
        } else if let data = buffer.int32ChannelData {
            var temp = [Float](repeating: 0, count: frames)
            var scale: Float = 1 / 2_147_483_648
            for c in 0..<channels {
                vDSP_vflt32(data[c], 1, &temp, 1, vDSP_Length(frames))
                vDSP_vsma(temp, 1, &scale, mono, 1, &mono, 1, vDSP_Length(frames))
            }
        }
        if channels > 1 {
            var scale = 1 / Float(channels)
            vDSP_vsmul(mono, 1, &scale, &mono, 1, vDSP_Length(frames))
        }
        return mono
    }

    /// Converts any PCM buffer to mono float at `targetRate`.
    static func monoSamples(from buffer: AVAudioPCMBuffer, targetRate: Double) -> [Float] {
        let mono = monoSamples(from: buffer)
        guard !mono.isEmpty else { return [] }
        return resample(mono, from: buffer.format.sampleRate, to: targetRate)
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
        samples.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            var i = 0
            while i < samples.count && out.count < buckets {
                let end = min(samples.count, i + size)
                var peak: Float = 0
                vDSP_maxmgv(base + i, 1, &peak, vDSP_Length(end - i))
                out.append(peak)
                i = end
            }
        }
        var maxPeak: Float = 0
        vDSP_maxv(out, 1, &maxPeak, vDSP_Length(out.count))
        guard maxPeak > 0 else { return out }
        var scale = 1 / maxPeak
        vDSP_vsmul(out, 1, &scale, &out, 1, vDSP_Length(out.count))
        return out
    }
}
