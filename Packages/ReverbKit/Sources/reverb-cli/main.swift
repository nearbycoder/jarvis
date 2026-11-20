import ExecuTorch
import Foundation
import ReverbKit

// reverb-cli — exercise ReverbKit on macOS.
//
//   reverb-cli say      --models DIR [--voice NAME|voice.json] [--lang en]
//                       [--steps 6] [--seed N] [--speed 1] [--stream] --text "…" --out out.wav
//   reverb-cli clone    --models DIR [--backend …] --audio ref.wav --transcript "…" [--lang en] [--name N] --out voice.json
//   reverb-cli download --models DIR [--backend …]
//   reverb-cli tokenize "text"
//   reverb-cli normalize [--lang en] "text"
//   reverb-cli probe FILE.pte…

setvbuf(stdout, nil, _IONBF, 0)
let command = CommandLine.arguments.dropFirst().first ?? ""
let args = Array(CommandLine.arguments.dropFirst(2))
if command.isEmpty {
    print("usage: reverb-cli say|clone|download|tokenize|normalize|probe …")
    exit(2)
}

final class StderrSink: NSObject, LogSink {
    func log(level: LogLevel, timestamp: TimeInterval, filename: String, line: UInt, message: String) {
        FileHandle.standardError.write(Data("[ET \(Character(UnicodeScalar(UInt8(truncatingIfNeeded: level.rawValue))))] \(filename):\(line) \(message)\n".utf8))
    }
}
nonisolated(unsafe) let sink = StderrSink()
if CommandLine.arguments.contains("--log") { Log.shared.add(sink: sink) }

func option(_ name: String) -> String? {
    guard let i = args.firstIndex(of: "--\(name)"), i + 1 < args.count else { return nil }
    return args[i + 1]
}
func flag(_ name: String) -> Bool { args.contains("--\(name)") }
func positional() -> [String] {
    var out: [String] = []
    var skip = false
    for a in args {
        if skip { skip = false; continue }
        if a.hasPrefix("--") { skip = !["--stream"].contains(a); continue }
        out.append(a)
    }
    return out
}
func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

func makeEngine() -> (ReverbModelStore, ReverbModelSet) {
    guard let models = option("models") else { fail("--models DIR is required") }
    let backend = ReverbBackend(rawValue: option("backend") ?? "xnnpack") ?? .xnnpack
    var set = ReverbModelSet(backend: backend)
    if let encoder = option("encoder") {
        let url = URL(fileURLWithPath: models).appendingPathComponent(encoder)
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
        set.encoder = ReverbModelFile(fileName: encoder, url: url, size: size)
    }
    return (ReverbModelStore(root: URL(fileURLWithPath: models)), set)
}

func loadVoice(_ spec: String) throws -> ReverbVoice {
    if spec.hasSuffix(".json") { return try ReverbVoice.decode(from: Data(contentsOf: URL(fileURLWithPath: spec))) }
    guard let voice = try ReverbResources.presetVoice(named: spec) else { fail("unknown preset voice \(spec)") }
    return voice
}

func stats(_ audio: [Float]) -> String {
    let peak = audio.map(abs).max() ?? 0
    let rms = sqrt(audio.reduce(0) { $0 + Double($1 * $1) } / Double(max(audio.count, 1)))
    let clipped = audio.filter { abs($0) >= 0.999 }.count
    return String(format: "%.2f s, peak %.3f, rms %.4f (%.1f dBFS), clipped %d", Double(audio.count) / Reverb.sampleRate, peak, rms, 20 * log10(rms + 1e-12), clipped)
}

switch command {
case "probe":
    for path in positional() {
        let module = Module(filePath: path, loadMode: .mmap)
        do {
            try module.load()
            for name in try module.methodNames().sorted() {
                let md = try module.methodMetadata(name)
                print("\(URL(fileURLWithPath: path).lastPathComponent) \(name): backends=\(md.backendNames)")
            }
        } catch { print("\(path): ERROR \(error)") }
    }

case "loadtest":
    for path in positional() {
        let module = Module(filePath: path, loadMode: .mmap)
        do {
            try module.load()
            for name in try module.methodNames().sorted() where name != "get_model_schema" {
                do { try module.load(name); print(name, "loaded") } catch { print(name, "ERROR", error) }
            }
        } catch { print(path, "ERROR", error) }
    }

case "tokenize":
    guard let url = ReverbResources.tokenizerURL else { fail("no tokenizer") }
    let tokenizer = try ReverbTokenizer(url: url)
    print(tokenizer.encode(positional().joined(separator: " ")))

case "normalize":
    print(ReverbTextNormalizer().normalize(positional().joined(separator: " "), language: option("lang") ?? "en"))

case "download":
    let (store, set) = makeEngine()
    try await store.download(set) { p in print(String(format: "\r%5.1f%%", p * 100), terminator: "") }
    print("\ninstalled:", await store.isInstalled(set))

case "say":
    let (store, set) = makeEngine()
    guard let text = option("text"), let out = option("out") else { fail("--text and --out are required") }
    let voice = try loadVoice(option("voice") ?? "en_male_narrator_1")
    let language = option("lang") ?? voice.language
    var options = ReverbOptions(steps: Int(option("steps") ?? "6") ?? 6, seed: option("seed").flatMap(UInt32.init),
                                speed: Double(option("speed") ?? "1") ?? 1)
    if let max = option("max-chunk").flatMap(Double.init) { options.maxChunkDuration = max }
    let engine = ReverbEngine(store: store, modelSet: set)
    var t0 = Date()
    try await engine.load()
    print(String(format: "loaded %@ in %.2f s", set.backend.rawValue, Date().timeIntervalSince(t0)))
    print("chunks:", try await engine.chunks(of: text, voice: voice, language: language, options: options))
    t0 = Date()
    var audio: [Float] = []
    if flag("stream") {
        var first: Double?
        for try await chunk in engine.stream(text, voice: voice, language: language, options: options) {
            if first == nil { first = Date().timeIntervalSince(t0) }
            print(String(format: "  chunk %.2f s at +%.2f s", Double(chunk.count) / Reverb.sampleRate, Date().timeIntervalSince(t0)))
            audio += chunk
        }
        print(String(format: "time to first audio %.2f s", first ?? 0))
    } else {
        audio = try await engine.synthesize(text, voice: voice, language: language, options: options)
    }
    let elapsed = Date().timeIntervalSince(t0)
    let duration = Double(audio.count) / Reverb.sampleRate
    print(String(format: "synthesized in %.2f s → %@ — RTF %.3f", elapsed, stats(audio), elapsed / max(duration, 1e-6)))
    try ReverbAudio.writeWAV(audio, to: URL(fileURLWithPath: out))
    print("wrote", out)

case "render-voice":
    let (store, set) = makeEngine()
    guard let out = option("out") else { fail("--out is required") }
    let voice = try loadVoice(option("voice") ?? "en_male_narrator_1")
    let engine = ReverbEngine(store: store, modelSet: set)
    let audio = try await engine.referenceAudio(for: voice)
    print(stats(audio))
    try ReverbAudio.writeWAV(audio, to: URL(fileURLWithPath: out))

case "compare-voices":
    let a = try loadVoice(positional()[0]), b = try loadVoice(positional()[1])
    let frames = min(a.frames, b.frames)
    for cb in 0..<8 {
        var same = 0
        for f in 0..<frames where a.codes[cb * a.frames + f] == b.codes[cb * b.frames + f] { same += 1 }
        print("codebook \(cb): \(same)/\(frames) equal")
    }

case "window-check":
    // Compare windowed vs one-shot encoding on a clip short enough for one shot.
    let (store, set) = makeEngine()
    let engine = ReverbEngine(store: store, modelSet: set)
    let audio = try ReverbAudio.loadReference(url: URL(fileURLWithPath: option("audio")!))
    let frames = min(audio.count / Reverb.frameSamples, 180)
    let clip = Array(audio.prefix(frames * Reverb.frameSamples))
    for (w, o) in [(180, 30), (100, 20), (80, 20), (60, 15)] {
        let r = try await engine.debugEncodeAgreement(clip, window: w, overlap: o)
        print("window \(w)/\(o) on \(frames) frames: per-codebook agreement", r.map { String(format: "%.2f", $0) })
    }

case "encode-sweep":
    let (store, set) = makeEngine()
    let engine = ReverbEngine(store: store, modelSet: set)
    let base = try ReverbAudio.loadReference(url: URL(fileURLWithPath: option("audio")!))
    for frames in positional().compactMap(Int.init) {
        var audio = [Float](repeating: 0, count: frames * Reverb.frameSamples)
        for i in audio.indices { audio[i] = base[i % base.count] }
        print("frames \(frames)…", terminator: "")
        let v = try await engine.cloneVoice(name: "s", samples: audio, sampleRate: Reverb.sampleRate, transcript: "x", language: "en")
        print(" ok \(v.frames)")
    }

case "clone":
    let (store, set) = makeEngine()
    guard let audioPath = option("audio"), let transcript = option("transcript"), let out = option("out") else {
        fail("--audio, --transcript and --out are required")
    }
    let engine = ReverbEngine(store: store, modelSet: set)
    let t0 = Date()
    let voice = try await engine.cloneVoice(name: option("name") ?? "cloned", fileURL: URL(fileURLWithPath: audioPath),
                                            transcript: transcript, language: option("lang") ?? "en")
    print(String(format: "cloned in %.2f s: %d frames (%.2f s), speech_frames %d, transcript: %@",
                 Date().timeIntervalSince(t0), voice.frames, voice.duration, voice.speechFrames ?? -1, voice.transcript))
    try voice.jsonData().write(to: URL(fileURLWithPath: out))
    print("wrote", out)

default:
    fail("unknown command \(command)")
}
