import Foundation

/// Fixed shapes and rates of the Reverb programs.
public enum Reverb {
    /// Output and reference audio rate in Hz.
    public static let sampleRate: Double = 24_000
    /// Codec frames per second.
    public static let frameRate = 25
    /// Audio samples per codec frame (960).
    public static let frameSamples = 24_000 / 25
    /// Residual codebooks of the Higgs Audio v2 codec.
    public static let codebooks = 8
    /// Codes per codebook; the next id (1024) marks a masked slot.
    public static let codes = 1024
    static let maskCode: Int64 = 1024
    /// Languages Reverb speaks.
    public static let languages = ["de", "en", "es", "fr", "it", "pl", "pt"]

    /// Shortest / longest reference clip the codec encoder and backbone accept (frames).
    public static let referenceFrameRange = 25...500
    /// Recommended reference duration for cloning, seconds.
    public static let recommendedReferenceSeconds = 3.0...10.0
}

/// A voice to speak in: a reference clip's codec codes plus what it says.
///
/// The JSON form is identical to the preset files in the Reverb-TTS repository
/// (`voices/*.json`), so voices can be exchanged with the Python and React Native runtimes.
public struct ReverbVoice: Codable, Sendable, Hashable, Identifiable {
    public var id: String { name }
    public var name: String
    /// ISO 639-1 language of the clip (one of `Reverb.languages`).
    public var language: String
    /// What the clip says, normalized.
    public var transcript: String
    /// Codec frames of the clip.
    public var frames: Int
    /// Duration in seconds.
    public var duration: Double
    /// Frames spent speaking (silent edges dropped, long pauses capped); drives the pace estimate.
    public var speechFrames: Int?
    /// Codec codes, flat row-major `[8, frames]`, each in `0..<1024`.
    public var codes: [Int]

    public init(name: String, language: String, transcript: String, frames: Int, duration: Double, speechFrames: Int?, codes: [Int]) {
        self.name = name
        self.language = language
        self.transcript = transcript
        self.frames = frames
        self.duration = duration
        self.speechFrames = speechFrames
        self.codes = codes
    }

    enum CodingKeys: String, CodingKey {
        case name, language, transcript, frames, duration, codes
        case speechFrames = "speech_frames"
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        codes = try c.decode([Int].self, forKey: .codes)
        transcript = try c.decode(String.self, forKey: .transcript)
        language = try c.decode(String.self, forKey: .language)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? "voice"
        let frames = try c.decodeIfPresent(Int.self, forKey: .frames) ?? codes.count / Reverb.codebooks
        self.frames = frames
        duration = try c.decodeIfPresent(Double.self, forKey: .duration) ?? Double(frames) / Double(Reverb.frameRate)
        speechFrames = try c.decodeIfPresent(Int.self, forKey: .speechFrames)
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(name, forKey: .name)
        try c.encode(language, forKey: .language)
        try c.encode(transcript, forKey: .transcript)
        try c.encode(frames, forKey: .frames)
        try c.encode(duration, forKey: .duration)
        try c.encodeIfPresent(speechFrames, forKey: .speechFrames)
        try c.encode(codes, forKey: .codes)
    }

    /// Reference frames as the program sees them.
    var referenceFrames: Int { codes.count / Reverb.codebooks }

    /// Throws unless the voice is something the programs accept.
    public func validate() throws {
        let frames = codes.count / Reverb.codebooks
        guard codes.count % Reverb.codebooks == 0,
              (2...512).contains(frames),
              codes.allSatisfy({ (0..<Reverb.codes).contains($0) }),
              !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              Reverb.languages.contains(language),
              speechFrames.map({ $0 > 0 }) ?? true
        else {
            throw ReverbError.invalidVoice("A voice holds [8, frames] codes below 1024 with 2 to 512 frames, a transcript and a supported language.")
        }
    }

    public static func decode(from data: Data) throws -> ReverbVoice {
        try JSONDecoder().decode(ReverbVoice.self, from: data)
    }

    public func jsonData() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(self)
    }
}

public enum ReverbError: Error, LocalizedError, Sendable {
    case modelsMissing([String])
    case notLoaded
    case invalidVoice(String)
    case invalidArgument(String)
    case unsupportedLanguage(String)
    case runtime(String)
    case download(String)
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .modelsMissing(let files): "Reverb model files are not installed: \(files.joined(separator: ", "))"
        case .notLoaded: "The Reverb engine is not loaded."
        case .invalidVoice(let m): "Invalid voice: \(m)"
        case .invalidArgument(let m): m
        case .unsupportedLanguage(let l): "Reverb does not speak '\(l)'. Supported: \(Reverb.languages.joined(separator: ", "))."
        case .runtime(let m): "Reverb runtime error: \(m)"
        case .download(let m): "Model download failed: \(m)"
        case .cancelled: "Cancelled."
        }
    }
}
