import Accelerate
@preconcurrency import AVFoundation
import Foundation
import ReverbKit

/// Downloads remote audio/video files, decodes them to mono 24 kHz PCM via `AVAssetReader`, and
/// scores candidate windows for background cleanliness and single-speaker consistency before
/// cloning with Reverb.
enum VoiceAudioProcessor {
    static let targetSampleRate: Double = Reverb.sampleRate // 24_000 Hz
    /// Hard cap per download (18 MB) so long podcasts or videos never blow device memory.
    static let maxDownloadBytes = 18 * 1024 * 1024
    /// Maximum audio decoded into RAM for sliding-window cleanliness analysis (75 s @ 24 kHz ≈ 7.2 MB).
    static let maxAnalysisSeconds: Double = 75

    struct CleanCandidate: Sendable {
        var samples: [Float]
        var startSeconds: Double
        var durationSeconds: Double
        var report: QualityReport
    }

    struct QualityReport: Sendable, Equatable {
        /// 12th-percentile frame RMS (dBFS) — represents background noise / music bed during pauses.
        var noiseFloorDB: Float
        /// 85th-percentile frame RMS (dBFS) — represents active speech level.
        var speechPeakDB: Float
        /// Signal-to-noise ratio (`speechPeakDB - noiseFloorDB`). Studio speech is typically 22–45 dB.
        var snrDB: Float
        /// Fraction of frames containing active speech (ideal: 0.48–0.88).
        var activeSpeechRatio: Float
        /// Fraction of quiet pause frames near noise floor (catches continuous background music).
        var pauseRatio: Float
        /// Fraction of clipped samples (`|x| >= 0.985`).
        var clippingRatio: Float
        /// Maximum median pitch jump across 2-second voiced sub-chunks (in semitones).
        var maxPitchJumpSemitones: Float
        /// Maximum spectral-timbre divergence across 2-second voiced sub-chunks (0…1).
        var maxTimbreShift: Float
        /// True when acoustic metrics suggest a second speaker entered the window.
        var multiSpeakerSuspected: Bool
        /// Overall cleanliness score (0…100).
        var score: Double
        /// Non-nil when the window fails cleanliness or single-speaker requirements.
        var rejectionReason: String?

        var isAcceptable: Bool { rejectionReason == nil }

        var summary: String {
            String(format: "SNR %.0f dB, noise floor %.0f dB, speech %.0f%%, pitch variance %.1f st, score %.0f/100",
                   snrDB, noiseFloorDB, activeSpeechRatio * 100, maxPitchJumpSemitones, score)
        }
    }

    // MARK: Download & Decode

    /// Downloads an audio (or video-with-audio) URL to a temporary file, using HTTP byte-range slicing
    /// for huge MP3 files so long podcasts/lectures skip intros and download quickly.
    static func downloadAudio(
        from rawURL: URL,
        startSeconds: Double? = nil,
        session: URLSession = .shared
    ) async throws -> (fileURL: URL, usedByteRangeOffset: Bool) {
        let resolvedURL = try await resolvePlayableAudioURL(rawURL, session: session)
        let ext = preferredFileExtension(for: resolvedURL, mimeType: nil)

        // Probe size / MIME / range support via HEAD (best-effort).
        var headReq = URLRequest(url: resolvedURL)
        headReq.httpMethod = "HEAD"
        headReq.setValue(NativeTools.desktopUserAgent, forHTTPHeaderField: "User-Agent")
        headReq.timeoutInterval = 12
        var probedMime = ""
        var probedLength: Int64 = -1
        var acceptsRanges = false
        if let (_, resp) = try? await session.data(for: headReq), let http = resp as? HTTPURLResponse {
            if (200..<400).contains(http.statusCode) {
                probedMime = http.mimeType?.lowercased() ?? ""
                probedLength = http.expectedContentLength
                let ar = http.value(forHTTPHeaderField: "Accept-Ranges")?.lowercased() ?? ""
                acceptsRanges = ar.contains("bytes")
            }
        }

        if isUnsupportedOgg(url: resolvedURL, mimeType: probedMime) {
            throw ToolError("That file is Ogg/Opus (\(probedMime.isEmpty ? resolvedURL.pathExtension : probedMime)), which iOS cannot decode natively. Pick an MP3, FLAC, WAV, or M4A clip instead.")
        }

        let isMP3 = probedMime.contains("mpeg") || probedMime.contains("mp3") || ext == "mp3"
        let tempDir = FileManager.default.temporaryDirectory
        let fileExt = preferredFileExtension(for: resolvedURL, mimeType: probedMime)

        // For large MP3 files (> 10 MB) on range-capable servers, grab a clean ~3.5 MB slice
        // past the intro so we don't download a 60 MB podcast or clone intro music/ads.
        if isMP3, acceptsRanges, probedLength > 10 * 1024 * 1024 {
            let sliceBytes: Int64 = 3_600_000 // ~3–4 minutes at 128 kbps
            let offset: Int64
            if let startSeconds, startSeconds > 0 {
                offset = min(max(0, Int64(startSeconds * 16_000)), max(0, probedLength - sliceBytes))
            } else {
                // Skip intro music/sponsor reads (~12% into the file, at least 1.2 MB).
                offset = min(max(1_200_000, probedLength / 8), max(0, probedLength - sliceBytes))
            }
            let endByte = min(probedLength - 1, offset + sliceBytes - 1)
            var rangeReq = URLRequest(url: resolvedURL)
            rangeReq.setValue(NativeTools.desktopUserAgent, forHTTPHeaderField: "User-Agent")
            rangeReq.setValue("bytes=\(offset)-\(endByte)", forHTTPHeaderField: "Range")
            rangeReq.timeoutInterval = 30
            let (data, response) = try await session.data(for: rangeReq)
            if let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode), data.count > 16_384 {
                let aligned = alignMP3Frame(data)
                let outURL = tempDir.appending(path: "jarvis-voice-\(UUID().uuidString).mp3")
                try aligned.write(to: outURL, options: .atomic)
                return (outURL, true)
            }
        }

        // Standard bounded streaming download (caps at maxDownloadBytes).
        var req = URLRequest(url: resolvedURL)
        req.setValue(NativeTools.desktopUserAgent, forHTTPHeaderField: "User-Agent")
        req.timeoutInterval = 40
        let (bytes, response) = try await session.bytes(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw ToolError("Invalid HTTP response downloading audio.")
        }
        guard (200..<400).contains(http.statusCode) else {
            throw ToolError("HTTP \(http.statusCode) downloading audio from \(resolvedURL.host() ?? resolvedURL.absoluteString).")
        }
        let mime = http.mimeType?.lowercased() ?? probedMime
        if isUnsupportedOgg(url: resolvedURL, mimeType: mime) {
            throw ToolError("That file is Ogg/Opus, which iOS cannot decode natively. Pick an MP3, FLAC, WAV, or M4A clip instead.")
        }
        if mime.contains("text/html") {
            throw ToolError("That URL returned an HTML web page instead of an audio file. Pass a direct MP3, FLAC, WAV, or M4A URL.")
        }

        let finalExt = preferredFileExtension(for: response.url ?? resolvedURL, mimeType: mime.isEmpty ? nil : mime)
        let outURL = tempDir.appending(path: "jarvis-voice-\(UUID().uuidString).\(finalExt.isEmpty ? fileExt : finalExt)")
        FileManager.default.createFile(atPath: outURL.path, contents: nil)
        var complete = false
        defer { if !complete { try? FileManager.default.removeItem(at: outURL) } }
        let handle = try FileHandle(forWritingTo: outURL)
        defer { try? handle.close() }

        var chunk = Data()
        chunk.reserveCapacity(65_536)
        var total = 0
        for try await byte in bytes {
            chunk.append(byte)
            total += 1
            if chunk.count >= 65_536 {
                try handle.write(contentsOf: chunk)
                chunk.removeAll(keepingCapacity: true)
            }
            if total >= maxDownloadBytes { break }
        }
        if !chunk.isEmpty { try handle.write(contentsOf: chunk) }
        guard total > 4_096 else {
            throw ToolError("Downloaded audio file was empty or too small (\(total) bytes).")
        }
        complete = true
        return (outURL, false)
    }

    /// If `url` is an HTML page containing an embedded `<audio>` or direct audio file link, extracts it.
    private static func resolvePlayableAudioURL(_ url: URL, session: URLSession) async throws -> URL {
        guard let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme) else {
            throw ToolError("Audio URL must be http or https.")
        }
        let pathExt = url.pathExtension.lowercased()
        let directExts: Set<String> = ["mp3", "wav", "m4a", "flac", "aac", "aiff", "aif", "caf", "mp4", "mov"]
        if directExts.contains(pathExt) { return url }

        // Check HEAD to see if it's already audio/video (e.g. podcast redirect URL without extension).
        var head = URLRequest(url: url)
        head.httpMethod = "HEAD"
        head.setValue(NativeTools.desktopUserAgent, forHTTPHeaderField: "User-Agent")
        head.timeoutInterval = 12
        if let (_, resp) = try? await session.data(for: head), let http = resp as? HTTPURLResponse {
            let mime = http.mimeType?.lowercased() ?? ""
            if mime.hasPrefix("audio/") || mime.hasPrefix("video/") || mime == "application/octet-stream" {
                return resp.url ?? url
            }
            if mime.contains("html") {
                // Fetch lightweight page and look for direct audio sources.
                var get = URLRequest(url: resp.url ?? url)
                get.setValue(NativeTools.desktopUserAgent, forHTTPHeaderField: "User-Agent")
                get.timeoutInterval = 15
                if let (data, getResp) = try? await session.data(for: get) {
                    let html = String(decoding: data.prefix(250_000), as: UTF8.self)
                    if let extracted = extractDirectAudioLink(fromHTML: html, baseURL: getResp.url ?? url) {
                        return extracted
                    }
                }
            }
        }
        return url
    }

    static func extractDirectAudioLink(fromHTML html: String, baseURL: URL) -> URL? {
        let patterns = [
            #"<(?:audio|source)[^>]+src=["']([^"']+)["']"#,
            #"https?://[^"'\s<>]+\.(?:flac|wav|mp3|m4a|aac)(?:\?[^"'\s<>]*)?"#,
        ]
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { continue }
            let range = NSRange(html.startIndex..., in: html)
            for match in regex.matches(in: html, range: range) {
                let groupIdx = match.numberOfRanges > 1 ? 1 : 0
                guard let r = Range(match.range(at: groupIdx), in: html) else { continue }
                let raw = HTMLText.decodeEntities(String(html[r]))
                guard let candidate = URL(string: raw, relativeTo: baseURL)?.absoluteURL else { continue }
                let ext = candidate.pathExtension.lowercased()
                if ["ogg", "oga", "opus"].contains(ext) { continue }
                return candidate
            }
        }
        return nil
    }

    private static func alignMP3Frame(_ data: Data) -> Data {
        // Align to an MPEG Layer III sync header (0xFF followed by 0xE0..0xFF mask, valid version/layer).
        let limit = min(data.count - 4, 65_536)
        guard limit > 0 else { return data }
        for i in 0..<limit {
            let b0 = data[i], b1 = data[i + 1], b2 = data[i + 2]
            if b0 == 0xFF && (b1 & 0xE0) == 0xE0 && (b1 & 0x06) != 0x00 && (b2 & 0xF0) != 0xF0 && (b2 & 0x0C) != 0x0C {
                return data.subdata(in: i..<data.count)
            }
        }
        return data
    }

    private static func isUnsupportedOgg(url: URL, mimeType: String) -> Bool {
        let ext = url.pathExtension.lowercased()
        return ["ogg", "oga", "opus", "webm"].contains(ext)
            || mimeType.contains("ogg")
            || mimeType.contains("opus")
            || mimeType.contains("webm")
    }

    private static func preferredFileExtension(for url: URL, mimeType: String?) -> String {
        let ext = url.pathExtension.lowercased()
        let known: Set<String> = ["mp3", "wav", "m4a", "flac", "aac", "aiff", "aif", "caf", "mp4", "mov"]
        if known.contains(ext) { return ext }
        switch mimeType?.lowercased() ?? "" {
        case let m where m.contains("flac"): return "flac"
        case let m where m.contains("wav"): return "wav"
        case let m where m.contains("mp4") || m.contains("m4a") || m.contains("aac"): return "m4a"
        case let m where m.contains("aiff"): return "aiff"
        default: return "mp3"
        }
    }

    /// Decodes a local audio or video file into mono 24 kHz Float32 samples, bounded to `maxWindowSeconds`.
    static func decodeMono24k(
        fileURL: URL,
        startSeconds: Double? = nil,
        usedByteRangeOffset: Bool = false,
        maxWindowSeconds: Double = maxAnalysisSeconds
    ) async throws -> (samples: [Float], offsetSeconds: Double) {
        do {
            return try await decodeWithAssetReader(
                fileURL: fileURL,
                startSeconds: startSeconds,
                usedByteRangeOffset: usedByteRangeOffset,
                maxWindowSeconds: maxWindowSeconds
            )
        } catch {
            // Fallback for simple PCM containers when AVAssetReader refuses a quirky header.
            let (mono, rate) = try ReverbAudio.loadMono(url: fileURL)
            let resampled = try ReverbAudio.resample(mono, from: rate, to: targetSampleRate)
            let startIdx = usedByteRangeOffset ? 0 : min(resampled.count, Int(max(0, startSeconds ?? 0) * targetSampleRate))
            let maxCount = Int(maxWindowSeconds * targetSampleRate)
            let endIdx = min(resampled.count, startIdx + maxCount)
            guard startIdx < endIdx else { throw ToolError("Audio file contains no decodable samples.") }
            return (Array(resampled[startIdx..<endIdx]), Double(startIdx) / targetSampleRate)
        }
    }

    private static func decodeWithAssetReader(
        fileURL: URL,
        startSeconds: Double?,
        usedByteRangeOffset: Bool,
        maxWindowSeconds: Double
    ) async throws -> (samples: [Float], offsetSeconds: Double) {
        let asset = AVURLAsset(url: fileURL)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        guard let track = tracks.first else {
            throw ToolError("No audio track found in that file.")
        }
        let durationCM = try await asset.load(.duration)
        let totalDuration = durationCM.seconds.isFinite ? max(0, durationCM.seconds) : 0

        let effectiveStart: Double
        if usedByteRangeOffset {
            effectiveStart = 0
        } else if let startSeconds, startSeconds > 0 {
            effectiveStart = totalDuration > 0 ? min(startSeconds, max(0, totalDuration - 5)) : startSeconds
        } else if totalDuration > 120 {
            // For long local files (e.g., 20-minute lecture), skip likely intro music/credits.
            effectiveStart = min(35, totalDuration * 0.12)
        } else {
            effectiveStart = 0
        }

        let reader = try AVAssetReader(asset: asset)
        if totalDuration > 0 {
            let startCM = CMTime(seconds: effectiveStart, preferredTimescale: 24_000)
            let durCM = CMTime(seconds: min(maxWindowSeconds, max(1, totalDuration - effectiveStart)), preferredTimescale: 24_000)
            reader.timeRange = CMTimeRange(start: startCM, duration: durCM)
        }

        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: targetSampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw ToolError("Could not configure audio reader.") }
        reader.add(output)
        guard reader.startReading() else {
            throw ToolError(reader.error?.localizedDescription ?? "Failed to decode audio file.")
        }

        let maxSamples = Int(maxWindowSeconds * targetSampleRate)
        var samples: [Float] = []
        samples.reserveCapacity(min(maxSamples, Int(targetSampleRate * 30)))

        while reader.status == .reading, samples.count < maxSamples {
            guard let sampleBuffer = output.copyNextSampleBuffer() else { break }
            guard let block = CMSampleBufferGetDataBuffer(sampleBuffer) else { continue }
            var length = 0
            var pointer: UnsafeMutablePointer<Int8>?
            let status = CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length, dataPointerOut: &pointer)
            guard status == kCMBlockBufferNoErr, let pointer, length >= MemoryLayout<Float>.size else { continue }
            let floatCount = min(length / MemoryLayout<Float>.size, maxSamples - samples.count)
            pointer.withMemoryRebound(to: Float.self, capacity: floatCount) { ptr in
                samples.append(contentsOf: UnsafeBufferPointer(start: ptr, count: floatCount))
            }
        }

        if reader.status == .failed {
            throw ToolError(reader.error?.localizedDescription ?? "Audio decoding failed.")
        }
        guard !samples.isEmpty else {
            throw ToolError("Audio decoded to 0 samples.")
        }
        return (samples, effectiveStart)
    }

    // MARK: Cleanliness & Single-Speaker Segment Selection

    /// Scans `samples` (mono 24 kHz) and returns up to `maxCandidates` cleanest single-speaker windows
    /// (each 3–19 seconds, trimmed cleanly on pause edges). Throws if every window fails cleanliness
    /// or single-speaker checks.
    static func selectCleanCandidates(
        from samples: [Float],
        sampleRate: Double = targetSampleRate,
        targetDuration: Double = 12.0,
        maxCandidates: Int = 3
    ) throws -> [CleanCandidate] {
        let totalDuration = Double(samples.count) / sampleRate
        guard totalDuration >= 3.0 else {
            throw ToolError(String(format: "Audio clip is too short (%.1f s; need at least 3 s).", totalDuration))
        }

        let clampedTarget = min(max(targetDuration, 4.0), 18.5)
        let windowDur = min(clampedTarget, totalDuration)
        let frameSize = max(1, Int(sampleRate * 0.02)) // 20 ms frames
        let frameCount = samples.count / frameSize
        guard frameCount >= 100 else {
            throw ToolError("Audio clip is too short to analyze.")
        }

        let metrics = extractFrameMetrics(samples: samples, sampleRate: sampleRate, frameSize: frameSize, frameCount: frameCount)
        let windowFrames = min(frameCount, Int((windowDur / 0.02).rounded()))
        let stepFrames = max(25, Int(1.0 / 0.02)) // 1 s stride

        var scored: [(startFrame: Int, endFrame: Int, report: QualityReport)] = []
        var start = 0
        while start + windowFrames <= frameCount {
            let end = start + windowFrames
            let report = evaluateWindow(samples: samples, metrics: metrics, startFrame: start, endFrame: end, frameSize: frameSize)
            scored.append((start, end, report))
            if start + windowFrames == frameCount { break }
            start = min(start + stepFrames, frameCount - windowFrames)
            if start == scored.last?.startFrame { break }
        }

        let acceptable = scored
            .filter { $0.report.isAcceptable }
            .sorted { $0.report.score > $1.report.score }

        guard !acceptable.isEmpty else {
            let best = scored.max(by: { $0.report.score < $1.report.score })?.report
            let reason = best?.rejectionReason ?? "Audio was not clean enough for voice cloning."
            let detail = best.map { " (\($0.summary))" } ?? ""
            throw ToolError("Rejected clip: \(reason)\(detail). Try a cleaner solo voice recording without background noise, music, or other speakers.")
        }

        // Pick up to `maxCandidates` well-separated top windows so retries cover different moments.
        var picked: [CleanCandidate] = []
        let minSeparationFrames = max(windowFrames / 2, Int(4.0 / 0.02))
        for item in acceptable {
            if picked.contains(where: { abs(Int($0.startSeconds / 0.02) - item.startFrame) < minSeparationFrames }) {
                continue
            }
            let rawStart = item.startFrame * frameSize
            let rawEnd = min(samples.count, item.endFrame * frameSize)
            var slice = Array(samples[rawStart..<rawEnd])
            let trimmed = ReverbAudio.trimSilence(slice, sampleRate: sampleRate, threshold: max(item.report.noiseFloorDB + 8, -48), keep: 0.12)
            if Double(trimmed.count) / sampleRate >= 3.0 {
                slice = trimmed
            }
            // Enforce Reverb's 20-second hard ceiling (<= 19.5 s -> <= 487 frames < 512 frame cap).
            let maxSliceSamples = Int(19.5 * sampleRate)
            if slice.count > maxSliceSamples {
                slice = Array(slice.prefix(maxSliceSamples))
            }
            picked.append(CleanCandidate(
                samples: slice,
                startSeconds: Double(item.startFrame) * 0.02,
                durationSeconds: Double(slice.count) / sampleRate,
                report: item.report
            ))
            if picked.count >= maxCandidates { break }
        }
        return picked
    }

    // MARK: Frame-level DSP analysis

    private struct FrameMetrics {
        var rmsDB: [Float]
        /// Fundamental frequency (Hz) if clearly voiced, else 0.
        var f0Hz: [Float]
        /// Normalized low-to-high spectral balance proxy (zero-crossing rate + high-energy ratio).
        var zcr: [Float]
        /// High-frequency / total energy ratio proxy (approximated via first-difference energy).
        var brightness: [Float]
    }

    private static func extractFrameMetrics(
        samples: [Float],
        sampleRate: Double,
        frameSize: Int,
        frameCount: Int
    ) -> FrameMetrics {
        var rmsDB = [Float](repeating: -90, count: frameCount)
        var f0Hz = [Float](repeating: 0, count: frameCount)
        var zcr = [Float](repeating: 0, count: frameCount)
        var brightness = [Float](repeating: 0, count: frameCount)

        let minLag = max(1, Int(sampleRate / 340.0)) // ~340 Hz upper F0
        let maxLag = min(frameSize - 2, Int(sampleRate / 75.0)) // ~75 Hz lower F0

        samples.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            for f in 0..<frameCount {
                let ptr = base + f * frameSize
                var rms: Float = 0
                vDSP_rmsqv(ptr, 1, &rms, vDSP_Length(frameSize))
                let db = 20 * log10(max(rms, 1e-6))
                rmsDB[f] = db

                // Zero-crossing rate + first-difference brightness (measures high-frequency / spectral tilt).
                var crossings = 0
                var diffEnergy: Float = 0
                var totalEnergy: Float = 0
                var prev = ptr[0]
                for i in 1..<frameSize {
                    let cur = ptr[i]
                    if (cur >= 0 && prev < 0) || (cur < 0 && prev >= 0) { crossings += 1 }
                    let d = cur - prev
                    diffEnergy += d * d
                    totalEnergy += cur * cur
                    prev = cur
                }
                zcr[f] = Float(crossings) / Float(frameSize)
                brightness[f] = totalEnergy > 1e-9 ? min(1, sqrt(diffEnergy / totalEnergy) * 0.5) : 0

                // Estimate pitch F0 via normalized autocorrelation on voiced-candidate frames,
                // choosing the shortest-lag (fundamental) peak to avoid 2x/3x subharmonic octave errors.
                if db > -42 && zcr[f] < 0.28 && maxLag > minLag {
                    var e0: Float = 0
                    let spanCount = frameSize - maxLag
                    vDSP_svesq(ptr, 1, &e0, vDSP_Length(spanCount))
                    if e0 > 1e-7 {
                        let span = vDSP_Length(spanCount)
                        let lags = Array(stride(from: minLag, through: maxLag, by: 2))
                        var corrs = [Float](repeating: 0, count: lags.count)
                        var bestCorr: Float = 0
                        for (idx, lag) in lags.enumerated() {
                            var dot: Float = 0
                            var e1: Float = 0
                            vDSP_dotpr(ptr, 1, ptr + lag, 1, &dot, span)
                            vDSP_svesq(ptr + lag, 1, &e1, span)
                            let denom = sqrt(e0 * e1)
                            if denom > 1e-7 {
                                let r = dot / denom
                                corrs[idx] = r
                                if r > bestCorr { bestCorr = r }
                            }
                        }
                        if bestCorr > 0.52 {
                            // First local maximum reaching >= 85% of the global correlation peak is the true F0 period.
                            let threshold = max(0.52, bestCorr * 0.85)
                            var chosenLag = 0
                            for i in 1..<(corrs.count - 1) {
                                if corrs[i] >= threshold && corrs[i] >= corrs[i - 1] && corrs[i] >= corrs[i + 1] {
                                    chosenLag = lags[i]
                                    break
                                }
                            }
                            if chosenLag == 0, let maxIdx = corrs.firstIndex(of: bestCorr) {
                                chosenLag = lags[maxIdx]
                            }
                            if chosenLag > 0 {
                                f0Hz[f] = Float(sampleRate) / Float(chosenLag)
                            }
                        }
                    }
                }
            }
        }
        return FrameMetrics(rmsDB: rmsDB, f0Hz: f0Hz, zcr: zcr, brightness: brightness)
    }

    private static func evaluateWindow(
        samples: [Float],
        metrics: FrameMetrics,
        startFrame: Int,
        endFrame: Int,
        frameSize: Int
    ) -> QualityReport {
        let count = endFrame - startFrame
        let dbSlice = Array(metrics.rmsDB[startFrame..<endFrame])
        let sortedDB = dbSlice.sorted()
        let noiseFloorDB = sortedDB[max(0, Int(Double(count) * 0.12))]
        let speechPeakDB = sortedDB[min(count - 1, Int(Double(count) * 0.85))]
        let snrDB = max(0, speechPeakDB - noiseFloorDB)

        let speechThreshold = max(noiseFloorDB + 9, -46)
        let pauseThreshold = noiseFloorDB + 6
        let activeCount = dbSlice.count { $0 > speechThreshold }
        let pauseCount = dbSlice.count { $0 <= pauseThreshold }
        let activeSpeechRatio = Float(activeCount) / Float(count)
        let pauseRatio = Float(pauseCount) / Float(count)

        // Clipping check across window samples.
        let sStart = startFrame * frameSize
        let sEnd = min(samples.count, endFrame * frameSize)
        var clipped = 0
        for i in stride(from: sStart, to: sEnd, by: 4) where abs(samples[i]) >= 0.985 { clipped += 1 }
        let clippingRatio = Float(clipped) / Float(max(1, (sEnd - sStart) / 4))

        // Single-speaker consistency check across 2-second sub-chunks inside the window.
        let chunkFrames = 100 // 2.0 s
        var chunkPitchesSemitones: [Float] = []
        var chunkBrightness: [Float] = []
        var chunkStart = startFrame
        while chunkStart + 40 <= endFrame {
            let chunkEnd = min(endFrame, chunkStart + chunkFrames)
            var voicedF0: [Float] = []
            var voicedBright: [Float] = []
            for f in chunkStart..<chunkEnd {
                if metrics.rmsDB[f] > speechThreshold, metrics.f0Hz[f] > 0 {
                    voicedF0.append(12 * log2(metrics.f0Hz[f] / 100.0)) // semitones relative to 100 Hz
                    voicedBright.append(metrics.brightness[f])
                }
            }
            if voicedF0.count >= 12 {
                voicedF0.sort()
                voicedBright.sort()
                chunkPitchesSemitones.append(voicedF0[voicedF0.count / 2])
                chunkBrightness.append(voicedBright[voicedBright.count / 2])
            }
            chunkStart += chunkFrames
        }

        let maxPitchJump: Float
        let maxTimbreShift: Float
        if chunkPitchesSemitones.count >= 2 {
            maxPitchJump = (chunkPitchesSemitones.max() ?? 0) - (chunkPitchesSemitones.min() ?? 0)
            maxTimbreShift = (chunkBrightness.max() ?? 0) - (chunkBrightness.min() ?? 0)
        } else {
            maxPitchJump = 0
            maxTimbreShift = 0
        }

        // Sharp simultaneous pitch jump (>= 6.5 semitones) or huge pitch shift (>= 8.5 st) indicates a different speaker.
        let multiSpeakerSuspected = maxPitchJump >= 8.5 || (maxPitchJump >= 6.0 && maxTimbreShift >= 0.14)

        var rejection: String?
        if speechPeakDB < -42 {
            rejection = "Clip is too quiet or silent"
        } else if snrDB < 13.5 {
            rejection = "Background noise or music is too loud (low SNR \(Int(snrDB)) dB)"
        } else if noiseFloorDB > -31 && snrDB < 20 {
            rejection = "High continuous background floor (\(Int(noiseFloorDB)) dB — likely music, crowd, or room noise)"
        } else if activeSpeechRatio < 0.38 {
            rejection = "Too little continuous speech in clip (\(Int(activeSpeechRatio * 100))%)"
        } else if count >= 250 && pauseRatio < 0.04 && snrDB < 24 {
            rejection = "No natural speech pauses detected (likely background music or overlapping voices)"
        } else if clippingRatio > 0.015 {
            rejection = "Audio is heavily clipped or distorted"
        } else if multiSpeakerSuspected {
            rejection = String(format: "Multiple speakers suspected (voice pitch shifted %.1f semitones)", maxPitchJump)
        }

        // Composite quality score (0…100).
        let snrScore = min(40.0, Double(max(0, snrDB - 10)) * 1.4)
        let floorScore = min(20.0, Double(max(0, -noiseFloorDB - 25)) * 0.65)
        let cadenceScore = max(0.0, 20.0 - abs(Double(activeSpeechRatio) - 0.70) * 45.0)
        let speakerScore = max(0.0, 20.0 - Double(maxPitchJump) * 2.2 - Double(maxTimbreShift) * 20.0)
        let score = max(0, min(100, snrScore + floorScore + cadenceScore + speakerScore))

        return QualityReport(
            noiseFloorDB: noiseFloorDB,
            speechPeakDB: speechPeakDB,
            snrDB: snrDB,
            activeSpeechRatio: activeSpeechRatio,
            pauseRatio: pauseRatio,
            clippingRatio: clippingRatio,
            maxPitchJumpSemitones: maxPitchJump,
            maxTimbreShift: maxTimbreShift,
            multiSpeakerSuspected: multiSpeakerSuspected,
            score: score,
            rejectionReason: rejection
        )
    }
}
