import Foundation
import ReverbKit
import SwiftData

/// Native tools and dynamic `<voice>` prompt section enabling an assistant to search for clean,
/// single-speaker voice clips, clone them on device with Reverb (up to 20 s), and immediately switch
/// its own main voice to the newly cloned clip — all inside a background worker while the user keeps talking.
@MainActor
final class VoiceToolbox {
    private let assistant: Assistant
    private let app: AppModel
    private let context: ModelContext

    #if DEBUG
    /// Optional clone override used by simulator self-tests when the ~400 MB Reverb encoder isn't downloaded.
    static var cloneOverrideForTesting: (@MainActor (_ name: String, _ samples: [Float], _ sampleRate: Double, _ transcript: String, _ language: String) async throws -> ReverbVoice)?
    /// Optional transcript override used by simulator self-tests when Whisper isn't downloaded.
    static var transcribeOverrideForTesting: (@MainActor (_ samples16k: [Float]) async throws -> DetailedTranscript)?
    #endif

    init(assistant: Assistant, app: AppModel, context: ModelContext) {
        self.assistant = assistant
        self.app = app
        self.context = context
    }

    var voices: [VoiceProfile] {
        (try? context.fetch(FetchDescriptor<VoiceProfile>(sortBy: [SortDescriptor(\.createdAt, order: .reverse)]))) ?? []
    }

    var currentVoice: VoiceProfile? {
        guard let id = assistant.voiceID else { return nil }
        return voices.first { $0.id == id }
    }

    static let foregroundGuide = """

    # Voices & voice cloning
    You can inspect your voice library (`list_voices`) and switch to an existing voice (`set_assistant_voice`) \
    directly in the foreground (see <voice>).
    - Whenever the user asks you to **grab, find, fetch, or clone a new voice** (from a person, character/style, \
      or audio URL) to use as your main voice, **always delegate it with `start_background_task` (`kind: "voice"`)** \
      so finding a clean solo clip, downloading, quality-checking, transcribing, and cloning with Reverb run in the \
      background while you keep talking. Confirm in one short sentence; once finished, you'll come back speaking in \
      the new voice!
    """

    static let workerGuide = """

    # Voice grabbing & cloning (STRICT cleanliness rules)
    You can search for direct audio clips (`search_voice_clips`), clone a voice on device (`clone_voice_from_url`), \
    and switch this assistant's voice (`set_assistant_voice`).
    CRITICAL QUALITY RULES — the cloned voice inherits EVERY sound in the clip:
    1. **Single speaker ONLY**: Pick a recording with ONLY ONE person speaking (studio monologue, BBC Voice clip, \
       solo lecture, audiobook reading, solo speech). Avoid interviews, podcasts with host+guest crosstalk, panels, \
       or clips with crowd noise/laughter.
    2. **Clean, dry background ONLY**: Avoid background music, soundtracks, heavy room echo, or static. Prefer \
       Wikimedia Commons solo voice clips (`.flac`/`.wav`) and Internet Archive solo lectures/speeches first.
    3. **Use `clone_voice_from_url`** with `apply_to_assistant: true` (default). It automatically downloads the clip, \
       scans up to 75 seconds to pick the cleanest 10–18 second solo speech window (within Reverb's 20-second limit), \
       rejects clips with background music/noise or multiple voices, transcribes on device with Whisper, clones with \
       Reverb, saves the voice to the library, and updates this assistant's main voice.
    4. **If `clone_voice_from_url` rejects a clip** for noise, music, or multiple speakers, do NOT give up on the \
       first try — try the next cleanest candidate URL (or a later `start_seconds` to skip intro music) up to 3 times.
    5. Once cloned and set as your voice, reply in 1–2 short, natural sentences — your reply will immediately be \
       spoken aloud in your brand-new voice!
    """

    var section: String {
        var text = "<voice>\n"
        if let v = currentVoice {
            text += "Current voice: \(v.name) (\(v.languageDisplayName)\(v.isPreset ? ", preset" : ", custom clone"))\n"
        } else {
            text += "Current voice: System default\n"
        }
        let custom = voices.filter { !$0.isPreset }
        if !custom.isEmpty {
            text += "Custom cloned voices: " + custom.prefix(12).map { "[\($0.name)] (\($0.language))" }.joined(separator: ", ") + "\n"
        }
        return text + "</voice>"
    }

    // MARK: Tools

    nonisolated func foregroundTools(includeDirectClone: Bool = false) -> [PiNativeTool] {
        var list = [listVoicesTool(), setAssistantVoiceTool()]
        if includeDirectClone {
            list += [searchVoiceClipsTool(), cloneVoiceFromURLTool()]
        }
        return list
    }

    nonisolated func workerTools() -> [PiNativeTool] {
        [listVoicesTool(), setAssistantVoiceTool(), searchVoiceClipsTool(), cloneVoiceFromURLTool()]
    }

    private nonisolated func listVoicesTool() -> PiNativeTool {
        PiNativeTool(
            name: "list_voices",
            description: "List all available custom cloned voices and preset voices in the library, marking the assistant's current voice.",
            parameters: #"{"type":"object","properties":{}}"#
        ) { [self] _ in await self.listVoices() }
    }

    private nonisolated func setAssistantVoiceTool() -> PiNativeTool {
        PiNativeTool(
            name: "set_assistant_voice",
            description: "Switch this assistant's main voice to an existing voice in the Voice Library by name.",
            parameters: #"{"type":"object","properties":{"name":{"type":"string","description":"Voice name from list_voices"}},"required":["name"]}"#
        ) { [self] json in try await self.setAssistantVoice(json) }
    }

    private nonisolated func searchVoiceClipsTool() -> PiNativeTool {
        PiNativeTool(
            name: "search_voice_clips",
            description: """
            Search open audio archives (Wikimedia Commons, Internet Archive, Apple Podcasts) for clean, single-speaker \
            voice recordings in iOS-decodable formats (FLAC, WAV, MP3, M4A). Prefer high solo-confidence results with no \
            music or second speakers.
            """,
            parameters: """
            {"type":"object","properties":{
              "query":{"type":"string","description":"Speaker name, narrator style, or topic (e.g. \\"David Attenborough\\", \\"Alan Watts\\", \\"British male narrator audiobook\\")"},
              "max_results":{"type":"integer","description":"Number of results (1-10, default 6)"}
            },"required":["query"]}
            """
        ) { json in
            let args = try ToolArguments(json)
            let query = try args.requiredString("query")
            let limit = min(max(args.int("max_results") ?? 6, 1), 10)
            let clips = await VoiceClipSearch.search(query: query, limit: limit)
            guard !clips.isEmpty else {
                return "No decodable audio clips found for \"\(query)\". Try a broader speaker name or use web_search to find a direct MP3/WAV/FLAC/M4A link."
            }
            return clips.enumerated().map { idx, c in
                let dur = c.durationSeconds.map { String(format: " · %.0fs", $0) } ?? ""
                return "\(idx + 1). \(c.title) [\(c.source), \(c.format)\(dur), solo-score \(c.soloConfidence)/100]\n   url: \(c.url)\n   note: \(c.notes)"
            }.joined(separator: "\n\n")
        }
    }

    private nonisolated func cloneVoiceFromURLTool() -> PiNativeTool {
        PiNativeTool(
            name: "clone_voice_from_url",
            description: """
            Download an audio/video URL, automatically extract the cleanest single-speaker speech window (up to 20 s), \
            reject noisy/musical/multi-speaker audio, transcribe on device with Whisper, clone the voice with Reverb, \
            save it to the Voice Library, and set it as this assistant's main voice.
            """,
            parameters: """
            {"type":"object","properties":{
              "url":{"type":"string","description":"Direct http(s) URL to an audio/video file (MP3, FLAC, WAV, M4A, MP4)"},
              "name":{"type":"string","description":"Display name for the cloned voice (e.g. \\"Alan Watts\\")"},
              "language":{"type":"string","enum":["en","de","es","fr","it","pl","pt"],"description":"Spoken language ISO code (default \\"en\\")"},
              "start_seconds":{"type":"number","description":"Optional start offset in seconds to skip intro music or another speaker"},
              "duration_seconds":{"type":"number","description":"Target clip length in seconds (4–19, default 12; Reverb supports up to 20 s)"},
              "apply_to_assistant":{"type":"boolean","description":"Immediately set this voice as the assistant's main voice (default true)"}
            },"required":["url","name"]}
            """
        ) { [self] json in try await self.cloneVoiceFromURL(json) }
    }

    // MARK: Implementations

    func listVoices() -> String {
        let all = voices
        guard !all.isEmpty else { return "No voices are installed yet." }
        let currentID = assistant.voiceID
        let custom = all.filter { !$0.isPreset }
        let presets = all.filter(\.isPreset)
        var lines: [String] = []
        if !custom.isEmpty {
            lines.append("Custom voices:")
            for v in custom {
                let mark = v.id == currentID ? " [CURRENT]" : ""
                lines.append("- \(v.name) (\(v.language), \(String(format: "%.1fs", v.durationSeconds)))\(mark)")
            }
        }
        if !presets.isEmpty {
            lines.append("Preset voices:")
            for v in presets {
                let mark = v.id == currentID ? " [CURRENT]" : ""
                lines.append("- \(v.name) (\(v.language))\(mark)")
            }
        }
        return lines.joined(separator: "\n")
    }

    func setAssistantVoice(_ json: String) throws -> String {
        let query = try ToolArguments(json).requiredString("name").lowercased()
        let all = voices
        let match = all.first(where: { $0.name.lowercased() == query })
            ?? all.first(where: { $0.name.lowercased().contains(query) })
        guard let match else {
            throw ToolError("No voice named \"\(query)\". Call list_voices to see available voices.")
        }
        assistant.voiceID = match.id
        try context.save()
        return "[voice:\(match.name)] Switched \(assistant.name)'s main voice to \"\(match.name)\" (\(match.languageDisplayName))."
    }

    func cloneVoiceFromURL(_ json: String) async throws -> String {
        let args = try ToolArguments(json)
        let urlString = try args.requiredString("url")
        guard let url = URL(string: urlString) else { throw ToolError("Invalid URL: \(urlString)") }
        let name = try args.requiredString("name")
        let langRaw = (args.string("language") ?? "en").lowercased()
        let language = VoiceLanguage(rawValue: langRaw)?.rawValue ?? "en"
        let startSeconds = (args.values["start_seconds"] as? NSNumber)?.doubleValue
        let durationSeconds = (args.values["duration_seconds"] as? NSNumber)?.doubleValue ?? 12.0
        let applyToAssistant = args.bool("apply_to_assistant") ?? true

        // 1. Download remote audio (bounded size; smart byte-range seek for large MP3s).
        let (fileURL, usedRange) = try await VoiceAudioProcessor.downloadAudio(from: url, startSeconds: startSeconds)
        defer { try? FileManager.default.removeItem(at: fileURL) }

        // 2. Decode up to 75 s of mono 24 kHz audio via AVAssetReader.
        let (decodedSamples, decodedOffset) = try await VoiceAudioProcessor.decodeMono24k(
            fileURL: fileURL,
            startSeconds: startSeconds,
            usedByteRangeOffset: usedRange
        )

        // 3. DSP cleanliness & single-speaker window selection (strictly <= 19.5 s for Reverb's 20 s limit).
        try Task.checkCancellation()
        let candidates = try VoiceAudioProcessor.selectCleanCandidates(
            from: decodedSamples,
            sampleRate: VoiceAudioProcessor.targetSampleRate,
            targetDuration: durationSeconds,
            maxCandidates: 3
        )

        // 4. Transcribe candidate windows on device with Whisper and reject any with music/crowd/garbled speech.
        var chosen: (candidate: VoiceAudioProcessor.CleanCandidate, transcript: String)?
        var lastTranscriptIssue = "No clean speech transcript found."

        for candidate in candidates {
            try Task.checkCancellation()
            let audio16k = AudioUtils.resample(candidate.samples, from: VoiceAudioProcessor.targetSampleRate, to: 16_000)
            let heard: DetailedTranscript
            #if DEBUG
            if let override = Self.transcribeOverrideForTesting {
                heard = try await override(audio16k)
            } else {
                heard = try await app.speech.transcribeDetailed(audio16k)
            }
            #else
            heard = try await app.speech.transcribeDetailed(audio16k)
            #endif

            if heard.containsBackgroundAudioMarker {
                lastTranscriptIssue = "Background music, applause, or singing detected by Whisper"
                continue
            }
            if let noSpeech = heard.noSpeechProb, noSpeech > 0.55 {
                lastTranscriptIssue = "Clip sounded like non-speech or background audio (no-speech \(Int(noSpeech * 100))%)"
                continue
            }
            if let avgLogprob = heard.avgLogprob, avgLogprob < -1.05 {
                lastTranscriptIssue = "Speech was unclear or noisy (low Whisper confidence)"
                continue
            }
            let cleanText = heard.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let words = cleanText.split(whereSeparator: \.isWhitespace)
            if cleanText.isEmpty || (candidate.durationSeconds >= 5 && words.count < 5) {
                lastTranscriptIssue = "Too few clear spoken words detected in the clip"
                continue
            }
            chosen = (candidate, cleanText)
            break
        }

        guard let selected = chosen else {
            throw ToolError("Rejected clip after speech check: \(lastTranscriptIssue). Try another cleaner solo voice clip or a different start_seconds.")
        }

        // 5. Clone the clean single-speaker clip on device with Reverb.
        try Task.checkCancellation()
        let clonedVoice: ReverbVoice
        #if DEBUG
        if let override = Self.cloneOverrideForTesting {
            clonedVoice = try await override(name, selected.candidate.samples, VoiceAudioProcessor.targetSampleRate, selected.transcript, language)
        } else {
            await app.voices.ensureReadyIfInstalled()
            clonedVoice = try await app.voices.cloneVoice(
                name: name,
                samples: selected.candidate.samples,
                sampleRate: VoiceAudioProcessor.targetSampleRate,
                transcript: selected.transcript,
                language: language
            )
        }
        #else
        await app.voices.ensureReadyIfInstalled()
        clonedVoice = try await app.voices.cloneVoice(
            name: name,
            samples: selected.candidate.samples,
            sampleRate: VoiceAudioProcessor.targetSampleRate,
            transcript: selected.transcript,
            language: language
        )
        #endif

        // 6. Save VoiceProfile + reference WAV clip, and apply to the assistant immediately.
        try Task.checkCancellation()
        let profile = VoiceProfile(
            name: name,
            language: language,
            transcript: selected.transcript,
            voiceData: try clonedVoice.jsonData(),
            isPreset: false,
            durationSeconds: selected.candidate.durationSeconds
        )
        let refFile = "\(profile.id.uuidString).wav"
        try? AudioUtils.writeWAV(
            selected.candidate.samples,
            sampleRate: VoiceAudioProcessor.targetSampleRate,
            to: VoiceService.customVoicesDirectory.appending(path: refFile)
        )
        profile.referenceAudioFile = refFile
        context.insert(profile)
        if applyToAssistant {
            assistant.voiceID = profile.id
        }
        try context.save()

        let absStart = decodedOffset + selected.candidate.startSeconds
        let appliedNote = applyToAssistant ? " and set as \(assistant.name)'s main voice" : " and saved to the Voice Library"
        return String(
            format: "[voice:%@] Cloned \"%@\" (%.1f s clean solo clip from %.0f s, %@)%@. Transcript: \"%@\"",
            profile.name,
            profile.name,
            selected.candidate.durationSeconds,
            absStart,
            selected.candidate.report.summary,
            appliedNote,
            String(selected.transcript.prefix(160))
        )
    }

    static func voiceName(inToolOutput output: String) -> String? {
        guard let match = output.prefixMatch(of: /\[voice:([^\]]+)\]/) else { return nil }
        return String(match.output.1)
    }
}
