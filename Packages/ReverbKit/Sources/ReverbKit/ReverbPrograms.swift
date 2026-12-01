import ExecuTorch
import Foundation

/// Thin wrappers over the three ExecuTorch programs. Not thread-safe; owned by `ReverbEngine`.
final class ReverbBackboneProgram {
    private let module: Module
    /// Prompt tokens / reference frames / target frames the program accepts.
    let promptTokens = 2...512
    let referenceFrames = 2...512
    let targetFrames = 4...1024

    init(url: URL) throws {
        module = Module(filePath: url.path, loadMode: .mmap)
        do {
            try module.load()
            for method in ["prefill", "step", "polish"] { try module.load(method) }
        } catch {
            throw ReverbError.runtime("Cannot load the backbone \(url.lastPathComponent): \(error.localizedDescription)")
        }
    }

    /// One chunk's session: the prompt and reference prefilled into a K/V cache every pass reads.
    final class Session {
        fileprivate let module: Module
        fileprivate let cache: AnyTensor
        let frames: Int
        let referenceFrames: Int

        fileprivate init(module: Module, cache: AnyTensor, frames: Int, referenceFrames: Int) {
            self.module = module
            self.cache = cache
            self.frames = frames
            self.referenceFrames = referenceFrames
        }

        /// One main pass over codebooks 0-1 of `tokens` (`[8, frames]`).
        func step(_ tokens: [Int64]) throws -> (confidence: [Float], prediction: [Int64], held: [Float]) {
            let outputs = try module.execute("step", [Tensor<Int64>(tokens, shape: [Reverb.codebooks, frames]), cache])
            guard outputs.count == 3,
                  let confidence: Tensor<Float> = outputs[0].tensor(),
                  let prediction: Tensor<Int64> = outputs[1].tensor(),
                  let held: Tensor<Float> = outputs[2].tensor()
            else { throw ReverbError.runtime("step returned unexpected outputs") }
            return (confidence.scalars(), prediction.scalars(), held.scalars())
        }

        /// Codebooks 2-7 for `tokens`, whose codebooks 0-1 are complete. Returns `[6, frames]` flat.
        func polish(_ tokens: [Int64]) throws -> [Int64] {
            let outputs = try module.execute("polish", [
                Tensor<Int64>(tokens, shape: [Reverb.codebooks, frames]),
                Tensor<Int64>([Int64(referenceFrames)], shape: [1]),
                cache,
            ])
            guard let fine: Tensor<Int64> = outputs.first?.tensor() else {
                throw ReverbError.runtime("polish returned no tensor")
            }
            return fine.scalars()
        }
    }

    func open(ids: [Int32], reference: [Int64], frames: Int) throws -> Session {
        let references = reference.count / Reverb.codebooks
        let outputs = try module.execute("prefill", [
            Tensor<Int64>(ids.map(Int64.init), shape: [ids.count]),
            Tensor<Int64>(reference, shape: [Reverb.codebooks, references]),
        ])
        guard let cache = outputs.first?.anyTensor else { throw ReverbError.runtime("prefill returned no cache") }
        // The output may live in the method's planned memory; keep a private copy across calls.
        return Session(module: module, cache: cache.copy(), frames: frames, referenceFrames: references)
    }
}

final class ReverbCodecDecoder {
    private let module: Module
    let frames = 4...1024
    private let paddedCapacity: Int
    private let paddedBuffer: UnsafeMutableBufferPointer<Int64>

    init(url: URL) throws {
        module = Module(filePath: url.path, loadMode: .mmap)
        paddedCapacity = Reverb.codebooks * frames.upperBound
        paddedBuffer = UnsafeMutableBufferPointer<Int64>.allocate(capacity: paddedCapacity)
        paddedBuffer.initialize(repeating: 0)
        do {
            try module.load()
            try module.load("forward")
        } catch {
            paddedBuffer.deallocate()
            throw ReverbError.runtime("Cannot load the codec decoder: \(error.localizedDescription)")
        }
    }

    deinit {
        paddedBuffer.deallocate()
    }

    /// `[8, frames]` codes → `frames × 960` samples at 24 kHz.
    func decode(_ codes: [Int64], frames: Int) throws -> [Float] {
        precondition(codes.count <= paddedCapacity)
        codes.withUnsafeBufferPointer { src in
            if let base = src.baseAddress {
                paddedBuffer.baseAddress!.update(from: base, count: codes.count)
            }
        }
        if codes.count < paddedCapacity {
            paddedBuffer.baseAddress!.advanced(by: codes.count).update(repeating: 0, count: paddedCapacity - codes.count)
        }
        let tensor = Tensor<Int64>(bytesNoCopy: UnsafeMutableRawPointer(paddedBuffer.baseAddress!), shape: [Reverb.codebooks, frames])
        let outputs = try module.forward(tensor)
        guard let audio: Tensor<Float> = outputs.first?.tensor() else { throw ReverbError.runtime("decoder returned no audio") }
        return audio.scalars()
    }
}

final class ReverbCodecEncoder {
    /// Exposed for tests: encode with an explicit window.
    func encodeForTesting(_ audio: [Float], window: Int, overlap: Int) throws -> [Int64] { try encode(audio, window: window, overlap: overlap) }

    private let module: Module
    let frames = 25...500

    init(url: URL, computeUnit: String? = ProcessInfo.processInfo.environment["REVERB_ENCODER_UNITS"]) throws {
        module = Module(filePath: url.path, loadMode: .mmap)
        do {
            if let computeUnit {
                let options = try BackendOptionsMap(options: ["CoreMLBackend": [BackendOption("compute_unit", computeUnit)]])
                try module.load(options: options)
            } else {
                try module.load()
            }
            try module.load("forward")
            if (try? module.methodMetadata("forward"))?.backendNames.contains("CoreMLBackend") == true {
                safeWindow = 180
            }
        } catch {
            throw ReverbError.runtime("Cannot load the codec encoder: \(error.localizedDescription)")
        }
    }

    /// Longest window encoded in one call. The Core ML encoder exports crash in BNNS from
    /// 185 frames on (despite their 500-frame range), so they get overlapping 180-frame
    /// windows; the XNNPACK export takes the whole 500-frame range at once.
    private(set) var safeWindow = 500
    static let windowOverlap = 30

    /// 24 kHz mono, a whole number of 960-sample frames → `[8, frames]` codes.
    func encode(_ audio: [Float]) throws -> [Int64] {
        try encode(audio, window: safeWindow, overlap: Self.windowOverlap)
    }

    private func encode(_ audio: [Float], window: Int, overlap: Int) throws -> [Int64] {
        let count = audio.count / Reverb.frameSamples
        guard count > window else { return try encodeWindow(audio) }
        // Keep each window's centre; the first/last windows keep their outer edges.
        var codes = [Int64](repeating: 0, count: Reverb.codebooks * count)
        // Each window has `overlap` frames of context on both sides of the part it keeps.
        var start = 0
        while start < count {
            let end = min(max(0, start - overlap) + window, count)
            let begin = max(0, end - window)
            let piece = try encodeWindow(Array(audio[(begin * Reverb.frameSamples)..<(end * Reverb.frameSamples)]))
            let width = end - begin
            let keepTo = end == count ? count : end - overlap
            for cb in 0..<Reverb.codebooks {
                for f in start..<keepTo { codes[cb * count + f] = piece[cb * width + (f - begin)] }
            }
            start = keepTo
        }
        return codes
    }

    private func encodeWindow(_ audio: [Float]) throws -> [Int64] {
        let count = audio.count / Reverb.frameSamples
        return try withPaddedTensor(Array(audio.prefix(count * Reverb.frameSamples)), capacity: frames.upperBound * Reverb.frameSamples,
                                    shape: [count, Reverb.frameSamples]) { input in
            let outputs = try module.forward(input)
            guard let codes: Tensor<Int64> = outputs.first?.tensor() else { throw ReverbError.runtime("encoder returned no codes") }
            return codes.scalars()
        }
    }
}

/// Runs `body` with a tensor over `values` whose storage is zero-padded to `capacity` elements.
///
/// The Core ML codec programs have flexible shapes, and Core ML's CPU (BNNS) kernels can read
/// past the end of an input sized exactly to its logical shape (seen as EXC_BAD_ACCESS in
/// `BNNSGraphContextExecute_v2` for some frame counts). Backing every input with an allocation
/// of the program's largest shape keeps those reads in bounds.
private func withPaddedTensor<T: Scalar, R>(_ values: [T], capacity: Int, shape: [Int], _ body: (Tensor<T>) throws -> R) throws -> R {
    precondition(values.count <= capacity)
    let buffer = UnsafeMutableBufferPointer<T>.allocate(capacity: capacity)
    defer { buffer.deallocate() }
    _ = buffer.initialize(from: values)
    let raw = UnsafeMutableRawBufferPointer(buffer)
    raw.baseAddress!.advanced(by: values.count * MemoryLayout<T>.stride)
        .initializeMemory(as: UInt8.self, repeating: 0, count: (capacity - values.count) * MemoryLayout<T>.stride)
    let tensor = Tensor<T>(bytesNoCopy: raw.baseAddress!, shape: shape)
    return try body(tensor)
}
